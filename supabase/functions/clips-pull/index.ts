// clips-pull — pulls YouTube Shorts into public.clips using the search terms
// and per-topic budgets owned by clip_topics (recomputed nightly from what
// people actually watch). Called by pg_cron (shared secret header) or by an
// admin from the Clips panel (JWT → is_admin check). Nothing is downloaded;
// we store ids + metadata and play through YouTube's embed.
//
// Per topic: `pull_budget` searches, rotating through `terms`. For each
// search: search.list (short videos, embeddable, last 120 days) → videos.list
// (duration / stats / embeddable / status) → keep ≤ 61 s, embeddable, public,
// not blocked by the topic's blocked_words → verify it's a real Short
// (HEAD youtube.com/shorts/<id> returns 200 for Shorts, 303 for normal
// videos) → upsert into clips with status 'approved'.
//
// Quota: search.list costs 100 units, videos.list 1; default 30 searches/run
// ≈ 3,100 units of the 10,000/day free quota.
//
// Secrets: YOUTUBE_API_KEY, SEND_PUSH_SECRET, SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY

const YT_KEY = Deno.env.get("YOUTUBE_API_KEY") || "";
const SHARED_SECRET = Deno.env.get("SEND_PUSH_SECRET") || "";
const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const ANON_KEY = Deno.env.get("SUPABASE_ANON_KEY") || "";

const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { "Content-Type": "application/json" } });
function safeEqual(a: string, b: string) { if (a.length !== b.length) return false; let r = 0; for (let i = 0; i < a.length; i++) r |= a.charCodeAt(i) ^ b.charCodeAt(i); return r === 0; }
async function sb(path: string, init: RequestInit = {}) {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/${path}`, { ...init, headers: { apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}`, "Content-Type": "application/json", Prefer: "return=representation", ...(init.headers || {}) } });
  const text = await res.text(); let data: any = null; try { data = text ? JSON.parse(text) : null; } catch { data = text; }
  if (!res.ok) throw new Error(`supabase ${path} ${res.status}: ${typeof data === "string" ? data : JSON.stringify(data).slice(0, 300)}`);
  return data;
}

// ISO 8601 duration (PT1M2S) → seconds
function isoToSeconds(iso: string): number {
  const m = /PT(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?/.exec(iso || "");
  if (!m) return 0;
  return (parseInt(m[1] || "0", 10) * 3600) + (parseInt(m[2] || "0", 10) * 60) + parseInt(m[3] || "0", 10);
}

async function isShort(id: string): Promise<boolean> {
  try {
    const r = await fetch(`https://www.youtube.com/shorts/${id}`, { method: "HEAD", redirect: "manual" });
    return r.status === 200;
  } catch { return true; } // network hiccup → don't drop it
}

// Channel topics (e.g. Lone Peak Overland): resolve @handle → channelId once,
// then list that channel's recent Shorts. No keyword filter, no blocked words.
async function pullChannel(topic: any, log: string[]) {
  let channelId: string | null = topic.channel_id || null;
  if (!channelId && topic.channel_handle) {
    const h = String(topic.channel_handle).replace(/^@/, "");
    const cr = await fetch(`https://www.googleapis.com/youtube/v3/channels?part=id&forHandle=${encodeURIComponent(h)}&key=${YT_KEY}`);
    if (cr.ok) { const cd = await cr.json(); channelId = cd.items && cd.items[0] && cd.items[0].id; }
    if (!channelId) {
      const ur = await fetch(`https://www.googleapis.com/youtube/v3/channels?part=id&forUsername=${encodeURIComponent(h)}&key=${YT_KEY}`);
      if (ur.ok) { const ud = await ur.json(); channelId = ud.items && ud.items[0] && ud.items[0].id; }
    }
    if (!channelId) {
      const qr = await fetch(`https://www.googleapis.com/youtube/v3/search?${new URLSearchParams({ part: "snippet", type: "channel", q: h.replace(/[-_]/g, " "), maxResults: "3", key: YT_KEY })}`);
      if (qr.ok) { const qd = await qr.json(); const hit = (qd.items || [])[0]; if (hit) { channelId = hit.id && hit.id.channelId; log.push(`channel @${h} resolved by search → ${hit.snippet && hit.snippet.title}`); } }
    }
    if (!channelId) { log.push(`channel @${h} not found`); await sb(`clip_topics?key=eq.${encodeURIComponent(topic.key)}`, { method: "PATCH", body: JSON.stringify({ last_pulled_at: new Date().toISOString() }) }); return { added: 0, seen: 0, quota: false }; }
    await sb(`clip_topics?key=eq.${encodeURIComponent(topic.key)}`, { method: "PATCH", body: JSON.stringify({ channel_id: channelId }) });
  }
  if (!channelId) return { added: 0, seen: 0, quota: false };
  // A channel's Shorts live in the auto playlist "UUSH" + channelId[2:]
  // (every item is a Short, so no HEAD check needed). 1 quota unit per page.
  // Falls back to search.list if the playlist is empty / unavailable.
  let ids: string[] = [];
  let fromPlaylist = false;
  try {
    const pl = "UUSH" + channelId.slice(2);
    let pageToken = "";
    for (let page = 0; page < 6; page++) {
      const pp = new URLSearchParams({ part: "contentDetails", playlistId: pl, maxResults: "50", key: YT_KEY });
      if (pageToken) pp.set("pageToken", pageToken);
      const pr = await fetch(`https://www.googleapis.com/youtube/v3/playlistItems?${pp}`);
      if (!pr.ok) { log.push(`shorts playlist ${pr.status}`); break; }
      const pd = await pr.json();
      ids.push(...((pd.items || []).map((i: any) => i.contentDetails && i.contentDetails.videoId).filter(Boolean)));
      fromPlaylist = true;
      pageToken = pd.nextPageToken || "";
      if (!pageToken) break;
    }
  } catch (e) { log.push(`shorts playlist error ${(e as Error).message}`); }
  if (!ids.length) {
    const sp = new URLSearchParams({ part: "snippet", type: "video", channelId, videoDuration: "short", order: "date", maxResults: "50", key: YT_KEY });
    const sr = await fetch(`https://www.googleapis.com/youtube/v3/search?${sp}`);
    if (!sr.ok) { log.push(`channel search ${sr.status}`); return { added: 0, seen: 0, quota: sr.status === 403 }; }
    ids = ((await sr.json()).items || []).map((i: any) => i.id && i.id.videoId).filter(Boolean);
  }
  if (!ids.length) return { added: 0, seen: 0, quota: false };
  const existing = await sb(`clips?source=eq.youtube&source_id=in.(${ids.map(encodeURIComponent).join(",")})&select=source_id`);
  const have = new Set((existing || []).map((r: any) => r.source_id));
  const fresh = ids.filter(id => !have.has(id));
  let added = 0;
  for (let off = 0; off < fresh.length; off += 50) {
    const chunk = fresh.slice(off, off + 50);
    const vr = await fetch(`https://www.googleapis.com/youtube/v3/videos?${new URLSearchParams({ part: "snippet,contentDetails,status", id: chunk.join(","), key: YT_KEY })}`);
    if (vr.ok) for (const v of ((await vr.json()).items || [])) {
      const dur = isoToSeconds(v.contentDetails?.duration);
      if (dur <= 0 || dur > 180 || v.status?.embeddable === false || v.status?.privacyStatus !== "public") continue; // Shorts run up to 3 min
      if (!fromPlaylist && !(await isShort(v.id))) continue;
      const thumbs = v.snippet?.thumbnails || {};
      try {
        await sb("clips", { method: "POST", headers: { Prefer: "resolution=ignore-duplicates" }, body: JSON.stringify({
          source: "youtube", source_id: v.id, title: String(v.snippet?.title || "").slice(0, 160), channel: String(v.snippet?.channelTitle || "").slice(0, 120),
          channel_url: `https://www.youtube.com/channel/${channelId}`, thumb_url: (thumbs.maxres || thumbs.standard || thumbs.high || thumbs.medium || {}).url || null,
          duration_s: dur, topic_key: topic.key, term: `channel:${channelId}`, published_at: v.snippet?.publishedAt || null,
        }) });
        added++;
      } catch (e) { log.push(`insert ${v.id}: ${(e as Error).message}`); }
    }
  }
  await sb(`clip_topics?key=eq.${encodeURIComponent(topic.key)}`, { method: "PATCH", body: JSON.stringify({ last_pulled_at: new Date().toISOString() }) });
  return { added, seen: ids.length, quota: false };
}

async function pullTopic(topic: any, searches: number, log: string[]) {
  const terms: string[] = Array.isArray(topic.terms) && topic.terms.length ? topic.terms : [topic.label];
  const blocked: string[] = (Array.isArray(topic.blocked_words) ? topic.blocked_words : []).map((w: string) => w.toLowerCase());
  let idx = Number(topic.next_term_idx) || 0;
  let added = 0, seen = 0;
  const since = new Date(Date.now() - 120 * 86400000).toISOString();
  for (let s = 0; s < searches; s++) {
    const term = terms[idx % terms.length]; idx++;
    const sp = new URLSearchParams({ part: "snippet", type: "video", videoDuration: "short", videoEmbeddable: "true", safeSearch: "strict", order: s % 2 === 0 ? "relevance" : "date", publishedAfter: since, maxResults: "25", q: term, key: YT_KEY, relevanceLanguage: "en" });
    const sr = await fetch(`https://www.googleapis.com/youtube/v3/search?${sp}`);
    if (!sr.ok) { log.push(`search "${term}" ${sr.status}: ${(await sr.text()).slice(0, 160)}`); if (sr.status === 403) return { added, seen, quota: true }; continue; }
    const sdata = await sr.json();
    const ids: string[] = (sdata.items || []).map((i: any) => i.id && i.id.videoId).filter(Boolean);
    if (!ids.length) continue;
    // Skip what we already have.
    const existing = await sb(`clips?source=eq.youtube&source_id=in.(${ids.map(encodeURIComponent).join(",")})&select=source_id`);
    const have = new Set((existing || []).map((r: any) => r.source_id));
    const fresh = ids.filter(id => !have.has(id));
    seen += ids.length;
    if (!fresh.length) continue;
    const vp = new URLSearchParams({ part: "snippet,contentDetails,statistics,status", id: fresh.join(","), key: YT_KEY });
    const vr = await fetch(`https://www.googleapis.com/youtube/v3/videos?${vp}`);
    if (!vr.ok) { log.push(`videos ${vr.status}`); continue; }
    const vdata = await vr.json();
    for (const v of (vdata.items || [])) {
      const dur = isoToSeconds(v.contentDetails?.duration);
      const title = String(v.snippet?.title || "");
      const low = title.toLowerCase();
      if (dur <= 0 || dur > 120) continue; // search pulls: ≤2 min (HEAD check confirms Shorts format)
      if (v.status?.embeddable === false || v.status?.privacyStatus !== "public") continue;
      if (v.status?.madeForKids) continue;
      if (blocked.some(w => w && low.includes(w))) continue;
      if (!(await isShort(v.id))) continue;
      const thumbs = v.snippet?.thumbnails || {};
      const thumb = (thumbs.maxres || thumbs.standard || thumbs.high || thumbs.medium || {}).url || null;
      try {
        await sb("clips", { method: "POST", headers: { Prefer: "resolution=ignore-duplicates" }, body: JSON.stringify({
          source: "youtube", source_id: v.id, title: title.slice(0, 160), channel: String(v.snippet?.channelTitle || "").slice(0, 120),
          channel_url: v.snippet?.channelId ? `https://www.youtube.com/channel/${v.snippet.channelId}` : null,
          thumb_url: thumb, duration_s: dur, topic_key: topic.key, term, published_at: v.snippet?.publishedAt || null,
        }) });
        added++;
      } catch (e) { log.push(`insert ${v.id}: ${(e as Error).message}`); }
    }
  }
  await sb(`clip_topics?key=eq.${encodeURIComponent(topic.key)}`, { method: "PATCH", body: JSON.stringify({ next_term_idx: idx % terms.length, last_pulled_at: new Date().toISOString() }) });
  return { added, seen, quota: false };
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "POST only" }, 405);
  // Auth: cron shared secret OR an admin's JWT.
  const secret = req.headers.get("x-trailhead-push-secret") || "";
  let authed = !!SHARED_SECRET && safeEqual(secret, SHARED_SECRET);
  if (!authed) {
    const jwt = (req.headers.get("authorization") || "").replace(/^Bearer\s+/i, "");
    if (jwt && ANON_KEY) {
      try {
        const u = await fetch(`${SUPABASE_URL}/auth/v1/user`, { headers: { apikey: ANON_KEY, Authorization: `Bearer ${jwt}` } });
        if (u.ok) {
          const user = await u.json();
          const prof = await sb(`profiles?id=eq.${user.id}&select=role&limit=1`);
          authed = !!(prof && prof[0] && prof[0].role === "admin");
        }
      } catch { /* unauthorized */ }
    }
  }
  if (!authed) return json({ error: "unauthorized" }, 401);
  if (!YT_KEY) return json({ error: "YOUTUBE_API_KEY not set" }, 500);
  let body: any = {}; try { body = await req.json(); } catch {}
  const cap = Math.max(1, Math.min(60, parseInt(body.max_searches, 10) || 30));
  const log: string[] = [];
  // Edge functions have a wall-clock limit; the Shorts HEAD checks make a full
  // run long. Process the least-recently-pulled topics first and stop after
  // ~100 s, reporting partial=true so the caller (admin button / cron twice
  // nightly) comes back for the rest.
  const started = Date.now();
  const topics = await sb(`clip_topics?enabled=eq.true&select=*&order=last_pulled_at.asc.nullsfirst,sort_order.asc`);
  const totalBudget = (topics || []).reduce((a: number, t: any) => a + Math.max(1, Number(t.pull_budget) || 1), 0) || 1;
  const scale = Math.min(1, cap / totalBudget);
  const out: Record<string, any> = {};
  let totalAdded = 0;
  let partial = false;
  for (const t of (topics || [])) {
    if (Date.now() - started > 100000) { partial = true; log.push("time budget reached — remaining topics next run"); break; }
    const isChannel = !!(t.channel_id || t.channel_handle);
    const n = isChannel ? 1 : Math.max(1, Math.round(Math.max(1, Number(t.pull_budget) || 1) * scale));
    const r = isChannel ? await pullChannel(t, log) : await pullTopic(t, n, log);
    out[t.key] = { searches: n, found: r.seen, added: r.added };
    totalAdded += r.added;
    if (r.quota) { log.push("quota exhausted — stopping"); break; }
  }
  return json({ ok: true, added: totalAdded, partial, topics: out, log: log.slice(0, 30) });
});
