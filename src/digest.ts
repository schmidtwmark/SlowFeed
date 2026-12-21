import { createHash } from 'crypto';
import { getPool, query } from './db.js';
import { logger } from './logger.js';
import { generateId, findSeenPostIds } from './dedup.js';
import { findLinkThumbnails } from './link-preview.js';
import { getConfig } from './config.js';
import { ocrImages } from './ocr.js';
import type { DigestPost, DigestItem, SourceType, DigestItemRow, PostLink } from './types/index.js';

/**
 * Generate a unique ID for a digest
 */
function generateDigestId(source: SourceType, timestamp: number): string {
  return `${source}_${timestamp}`;
}

/** Collect every post node in a thread tree (root + nested replies, not quotes). */
function collectThreadNodes(post: DigestPost): DigestPost[] {
  const out: DigestPost[] = [];
  const visited = new Set<DigestPost>();
  const walk = (p: DigestPost) => {
    if (visited.has(p)) return;
    visited.add(p);
    out.push(p);
    for (const r of p.replies ?? []) walk(r);
  };
  walk(post);
  return out;
}

/**
 * Filter posts to only include new ones (not already seen).
 * For threaded posts (Bluesky/Mastodon), keep the thread whenever ANY reply
 * in the tree is unseen so new replies in an already-seen thread aren't dropped,
 * and mark every already-seen node in kept threads with `metadata.previouslySeen`
 * so the client can default-collapse intermediate seen posts.
 */
export async function filterNewPosts(
  posts: DigestPost[],
  source: SourceType
): Promise<DigestPost[]> {
  const allPostIds: string[] = [];
  for (const post of posts) {
    for (const node of collectThreadNodes(post)) {
      allPostIds.push(node.postId);
    }
  }
  const seenPostIds = await findSeenPostIds(source, allPostIds);

  const newPosts: DigestPost[] = [];
  for (const post of posts) {
    const nodes = collectThreadNodes(post);
    let hasUnseen = false;
    for (const node of nodes) {
      if (seenPostIds.has(node.postId)) {
        node.metadata = { ...(node.metadata ?? {}), previouslySeen: true };
      } else {
        hasUnseen = true;
      }
    }
    if (hasUnseen) {
      newPosts.push(post);
    }
  }
  return newPosts;
}

/**
 * Create a digest from a collection of posts.
 * Stores structured post data in posts_json.
 */
/**
 * Create a digest containing a single synthetic post that surfaces a
 * polling failure to the user's feed. The user wanted these to show up
 * as posts (not just buried in logs) so they can read the error and
 * fix it themselves.
 */
export async function createErrorDigest(
  source: SourceType,
  errorMessage: string,
  scheduleId?: number,
  pollRunId?: number
): Promise<DigestItem | null> {
  const displayNames: Record<string, string> = {
    reddit: 'Reddit', bluesky: 'Bluesky', youtube: 'YouTube',
    discord: 'Discord', mastodon: 'Mastodon', rss: 'RSS',
  };
  const displayName = displayNames[source] ?? source;
  const errorPost: DigestPost = {
    // Per-source + per-message id so successive identical errors collapse
    // to the same seen_posts row instead of stacking forever.
    postId: `__error__:${source}:${createHash('sha1').update(errorMessage).digest('hex').slice(0, 16)}`,
    title: `⚠️ ${displayName} polling failed`,
    content: errorMessage,
    url: '',
    author: 'Slowfeed',
    publishedAt: new Date(),
    metadata: { isError: true },
  };
  return createDigest(source, [errorPost], scheduleId, pollRunId);
}

/**
 * For each post, find Tenor / Instagram URLs in its `content` and
 * scrape the page's og:image. The matching URLs are added as PostLink
 * entries (with `imageUrl` populated) so the client's existing
 * `LinkCardView` renders a tappable thumbnail card. Idempotent:
 * existing links with the same URL are skipped.
 */
async function enrichWithLinkThumbnails(posts: DigestPost[]): Promise<void> {
  for (const post of posts) {
    const text = post.content ?? '';
    if (!text) continue;
    const existingURLs = new Set((post.links ?? []).map(l => l.url));
    let thumbs;
    try {
      thumbs = await findLinkThumbnails(text);
    } catch {
      continue;
    }
    if (thumbs.length === 0) continue;
    const newLinks: PostLink[] = [];
    for (const t of thumbs) {
      if (existingURLs.has(t.pageUrl)) continue;
      existingURLs.add(t.pageUrl);
      newLinks.push({
        url: t.pageUrl,
        title: t.service === 'tenor' ? 'Tenor' : 'Instagram',
        imageUrl: t.imageUrl,
      });
    }
    if (newLinks.length > 0) {
      post.links = [...(post.links ?? []), ...newLinks];
    }
  }
}

/** Walk a post tree (replies + quoted posts) applying `visit` to every node. */
function walkPosts(posts: DigestPost[], visit: (p: DigestPost) => void): void {
  const seen = new Set<DigestPost>();
  const recurse = (p: DigestPost) => {
    if (seen.has(p)) return; // guard against any accidental shared reference
    seen.add(p);
    visit(p);
    for (const reply of p.replies ?? []) recurse(reply);
    if (p.quotedPost) recurse(p.quotedPost);
  };
  for (const p of posts) recurse(p);
}

/**
 * Read the text out of each post's images and stash it on the post, so search
 * can match words that only exist inside a picture — meme captions,
 * screenshots, the title card on a video's poster frame.
 *
 * Stored as `metadata.ocrText` and never rendered: it's an index, not content,
 * and OCR output is too noisy to show to a reader. `/api/posts/search` matches
 * against it alongside title/content/author.
 */
async function enrichWithImageOCR(posts: DigestPost[]): Promise<void> {
  const config = getConfig();
  if (!config.ocr_enabled) return;

  // Video poster frames count: the user's motivating case was a video whose
  // thumbnail carried the joke's setup text. For images, OCR only one URL
  // (preferring the smaller thumbnail when present) rather than both url + thumb.
  const urls: string[] = [];
  walkPosts(posts, p => {
    for (const m of p.media ?? []) {
      if (m.type === 'image') {
        urls.push(m.thumbnailUrl || m.url);
      } else if (m.thumbnailUrl) {
        urls.push(m.thumbnailUrl);
      }
    }
  });
  if (urls.length === 0) return;

  let textByURL: Map<string, string>;
  try {
    textByURL = await ocrImages(urls);
  } catch (err) {
    logger.warn(`OCR enrichment skipped: ${(err as Error).message}`);
    return;
  }

  walkPosts(posts, p => {
    const parts: string[] = [];
    for (const m of p.media ?? []) {
      for (const candidate of [m.url, m.thumbnailUrl]) {
        if (!candidate) continue;
        const text = textByURL.get(candidate);
        if (text) parts.push(text);
      }
    }
    if (parts.length === 0) return;
    const combined = Array.from(new Set(parts)).join('\n').trim();
    if (combined) {
      p.metadata = { ...(p.metadata ?? {}), ocrText: combined };
    }
  });
}

/** Flatten a post tree into DFS order, stripping nesting. */
function flattenSubtree(post: DigestPost): DigestPost[] {
  const out: DigestPost[] = [];
  const walk = (p: DigestPost) => {
    const { replies, ...rest } = p;
    out.push(rest as DigestPost);
    for (const r of replies ?? []) walk(r);
  };
  walk(post);
  return out;
}

/**
 * Bound reply-tree nesting. Foundation's JSON decoder on Apple platforms
 * refuses documents nested deeper than 512 levels ("Too many nested arrays
 * or dictionaries") — a Bluesky mega-thread chain a few hundred replies
 * deep made the whole digest undecodable in the client. Past `maxDepth`,
 * the remaining subtree is flattened into a linear replies list (DFS
 * order) — every post is kept, and the client caps visual indentation at
 * 4 bars anyway.
 */
export function capThreadDepth(posts: DigestPost[], maxDepth = 50): void {
  const walk = (p: DigestPost, depth: number) => {
    if (!p.replies || p.replies.length === 0) return;
    if (depth >= maxDepth) {
      p.replies = p.replies.flatMap(flattenSubtree);
      return;
    }
    for (const r of p.replies) walk(r, depth + 1);
  };
  for (const p of posts) walk(p, 0);
}

/** Strip characters PostgreSQL JSONB rejects (NUL and lone UTF-16 surrogates)
 *  from string values BEFORE JSON.stringify, so literal text like `\u0000` or
 *  `\ud83d` stays valid escaped JSON instead of leaving dangling backslashes. */
function sanitizeJsonStringValue(s: string): string {
  return s
    .replace(/\u0000/g, '')
    .replace(/[\uD800-\uDBFF](?![\uDC00-\uDFFF])/g, '')
    .replace(/(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/g, '');
}

export async function createDigest(
  source: SourceType,
  posts: DigestPost[],
  scheduleId?: number,
  pollRunId?: number
): Promise<DigestItem | null> {
  if (posts.length === 0) {
    logger.debug(`No posts to create digest for ${source}`);
    return null;
  }

  // Bound nesting BEFORE storing (see capThreadDepth) so the client's
  // JSON decoder can always read the digest back.
  capThreadDepth(posts);

  // Best-effort link-preview enrichment for Tenor / Instagram URLs in
  // post bodies. Adds a PostLink with the og:image so the client
  // renders a tappable thumbnail card instead of a bare URL. Failures
  // (network, no og tag, scraper-blocked) are silently skipped.
  await enrichWithLinkThumbnails(posts);

  // Index text inside images so search can find it (best-effort; never fails
  // the digest).
  await enrichWithImageOCR(posts);

  const timestamp = Date.now();
  const digestId = generateDigestId(source, timestamp);
  const displayNames: Record<string, string> = { reddit: 'Reddit', bluesky: 'Bluesky', youtube: 'YouTube', discord: 'Discord', mastodon: 'Mastodon', rss: 'RSS' };
  const title = `${displayNames[source] || source} Digest: ${posts.length} item${posts.length === 1 ? '' : 's'}`;
  const postIds = posts.map(p => p.postId);

  // Store structured post data (strip rawJson to save space)
  const postsJson: DigestPost[] = posts.map(p => {
    const { rawJson, ...rest } = p;
    return rest;
  });

  const content = '';
  const postsJsonStr = JSON.stringify(postsJson, (_key, value) =>
    typeof value === 'string' ? sanitizeJsonStringValue(value) : value
  );

  // Insert digest_items and seen_posts atomically in one transaction so a
  // failed digest insert never permanently burns posts in seen_posts.
  const client = await getPool().connect();
  try {
    await client.query('BEGIN');
    await client.query(
      `INSERT INTO digest_items (id, source, schedule_id, poll_run_id, title, content, post_count, post_ids, posts_json, published_at, created_at)
       VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9::jsonb, NOW(), NOW())
       ON CONFLICT (id) DO UPDATE SET
         content = $6,
         post_count = $7,
         post_ids = $8,
         posts_json = $9::jsonb,
         poll_run_id = $4`,
      [
        digestId, source, scheduleId ?? null, pollRunId ?? null,
        sanitizeJsonStringValue(title), content, posts.length, postIds,
        postsJsonStr,
      ]
    );

    const seenSet = new Set<string>();
    for (const post of posts) {
      for (const node of collectThreadNodes(post)) {
        const seenId = generateId(source, node.postId);
        if (seenSet.has(seenId)) continue;
        seenSet.add(seenId);
        await client.query(
          `INSERT INTO seen_posts (id, source, post_id, title, digest_id, added_at)
           VALUES ($1, $2, $3, $4, $5, NOW())
           ON CONFLICT (id) DO UPDATE SET digest_id = $5`,
          [seenId, source, node.postId, sanitizeJsonStringValue(node.title || ''), digestId]
        );
      }
    }

    await client.query('COMMIT');
  } catch (err) {
    await client.query('ROLLBACK').catch(() => {});
    const jsonSize = postsJsonStr.length;
    const preview = postsJsonStr.substring(0, 500);
    logger.error(`Failed to insert digest ${digestId} for ${source} (${posts.length} posts, JSON size: ${jsonSize} bytes)`);
    logger.error(`JSON preview: ${preview}...`);
    logger.error(`Post IDs: ${postIds.join(', ')}`);
    if (err instanceof Error) {
      logger.error(`Database error: ${err.message}`);
      if (err.stack) logger.error(err.stack);
    }
    throw err;
  } finally {
    client.release();
  }

  logger.info(`Created ${source} digest with ${posts.length} items: ${digestId}`);

  return {
    id: digestId, source,
    schedule_id: scheduleId ?? null,
    poll_run_id: pollRunId ?? null,
    poll_run_name: null,
    title, content,
    post_count: posts.length,
    post_ids: postIds,
    posts_json: postsJson,
    published_at: new Date(),
    created_at: new Date(),
    read_at: null,
    read_progress: 0,
    last_read_post_id: null,
  };
}

/**
 * Strip HTML tags and decode entities to get plain text.
 * Only runs when text actually contains HTML markup (legacy pre-posts_json
 * digests), so plain text like `Vec<String>`, Discord `<https://...>` URLs,
 * or `<@123>` mentions isn't mangled on every read.
 */
const LIKELY_HTML_RE = /<\/?(?:p|br|div|span|a|img|ul|ol|li|h[1-6]|blockquote|pre|code|strong|em|b|i|table|tr|td|th)\b[^>]*>/i;

export function stripHtml(html: string): string {
  if (!LIKELY_HTML_RE.test(html)) {
    return html;
  }
  return html
    .replace(/<br\s*\/?>/gi, '\n')
    .replace(/<\/p>/gi, '\n\n')
    .replace(/<\/div>/gi, '\n')
    .replace(/<\/li>/gi, '\n')
    .replace(/<li[^>]*>/gi, '• ')
    .replace(/<\/h[1-6]>/gi, '\n\n')
    .replace(/<[^>]+>/g, '')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'")
    .replace(/&nbsp;/g, ' ')
    .replace(/&amp;/g, '&')
    .replace(/\n{3,}/g, '\n\n')
    .trim();
}

// ---- Database operations ----

function parsePostsJson(raw: unknown): DigestItem['posts_json'] {
  if (!raw) return null;
  if (Array.isArray(raw)) return raw;
  if (typeof raw === 'string') {
    try { return JSON.parse(raw); } catch { return null; }
  }
  return null;
}

export async function getDigestItems(source?: SourceType): Promise<DigestItem[]> {
  // LEFT JOIN poll_runs so each digest can surface the schedule_name
  // captured at poll-run time. The sidebar uses this to label groups
  // with the schedule the user picked (e.g. "Morning Brew") instead
  // of a raw timestamp.
  let sql = `
    SELECT d.id, d.source, d.schedule_id, d.poll_run_id, d.title, d.content,
           d.post_count, d.post_ids, d.posts_json, d.published_at, d.created_at,
           d.read_at, d.read_progress, d.last_read_post_id, pr.schedule_name AS poll_run_name
    FROM digest_items d
    LEFT JOIN poll_runs pr ON pr.id = d.poll_run_id
  `;
  const params: string[] = [];
  if (source) {
    sql += ' WHERE d.source = $1';
    params.push(source);
  }
  sql += ' ORDER BY d.published_at DESC LIMIT 500';

  const { rows } = await query<DigestItemRow & { poll_run_name: string | null }>(sql, params);
  return rows.map(row => ({
    id: row.id,
    source: row.source as SourceType,
    schedule_id: row.schedule_id,
    poll_run_id: row.poll_run_id,
    poll_run_name: row.poll_run_name ?? null,
    title: row.title,
    content: row.content,
    post_count: row.post_count,
    post_ids: row.post_ids,
    posts_json: parsePostsJson(row.posts_json),
    published_at: row.published_at,
    created_at: row.created_at,
    read_at: row.read_at,
    read_progress: row.read_progress ?? 0,
    last_read_post_id: row.last_read_post_id,
  }));
}

export async function getDigestById(id: string): Promise<DigestItem | null> {
  const { rows } = await query<DigestItemRow & { poll_run_name: string | null }>(
    `SELECT d.id, d.source, d.schedule_id, d.poll_run_id, d.title, d.content,
            d.post_count, d.post_ids, d.posts_json, d.published_at, d.created_at,
            d.read_at, d.read_progress, d.last_read_post_id, pr.schedule_name AS poll_run_name
     FROM digest_items d
     LEFT JOIN poll_runs pr ON pr.id = d.poll_run_id
     WHERE d.id = $1`,
    [id]
  );
  if (rows.length === 0) return null;

  const row = rows[0];
  return {
    id: row.id,
    source: row.source as SourceType,
    schedule_id: row.schedule_id,
    poll_run_id: row.poll_run_id,
    poll_run_name: row.poll_run_name ?? null,
    title: row.title,
    content: row.content,
    post_count: row.post_count,
    post_ids: row.post_ids,
    posts_json: parsePostsJson(row.posts_json),
    published_at: row.published_at,
    created_at: row.created_at,
    read_at: row.read_at,
    read_progress: row.read_progress ?? 0,
    last_read_post_id: row.last_read_post_id,
  };
}

export async function markDigestAsRead(id: string): Promise<boolean> {
  const result = await query(
    `UPDATE digest_items SET read_at = NOW() WHERE id = $1 AND read_at IS NULL`,
    [id]
  );
  return (result.rowCount ?? 0) > 0;
}

export async function updateScrollPosition(id: string, postId: string): Promise<boolean> {
  const result = await query(
    `UPDATE digest_items SET last_read_post_id = $2 WHERE id = $1`,
    [id, postId]
  );
  return (result.rowCount ?? 0) > 0;
}

/**
 * Record how far through a digest the user has scrolled (0–1). Progress
 * only ever moves forward (GREATEST), and reaching the end (>= ~1.0)
 * sets read_at — that's now what "fully read" means, instead of merely
 * opening the digest.
 */
export async function updateReadProgress(id: string, progress: number): Promise<boolean> {
  const clamped = Math.max(0, Math.min(1, progress));
  const result = await query(
    `UPDATE digest_items
       SET read_progress = GREATEST(read_progress, $2),
           read_at = CASE WHEN $2 >= 0.999 AND read_at IS NULL THEN NOW() ELSE read_at END
     WHERE id = $1`,
    [id, clamped]
  );
  return (result.rowCount ?? 0) > 0;
}

export async function markDigestAsUnread(id: string): Promise<boolean> {
  const result = await query(
    `UPDATE digest_items SET read_at = NULL, read_progress = 0, last_read_post_id = NULL WHERE id = $1`,
    [id]
  );
  return (result.rowCount ?? 0) > 0;
}

export async function getDigestPosts(digestId: string): Promise<{
  postId: string;
  source: string;
  title: string | null;
}[]> {
  const { rows } = await query<{ post_id: string; source: string; title: string | null }>(
    `SELECT post_id, source, title FROM seen_posts WHERE digest_id = $1 ORDER BY added_at`,
    [digestId]
  );
  return rows.map(r => ({ postId: r.post_id, source: r.source, title: r.title }));
}

export async function pruneOldDigests(ttlDays: number): Promise<number> {
  const result = await query(
    `DELETE FROM digest_items
     WHERE created_at < NOW() - INTERVAL '1 day' * $1`,
    [ttlDays]
  );
  const deletedCount = result.rowCount ?? 0;
  if (deletedCount > 0) logger.info(`Pruned ${deletedCount} old digest items`);
  return deletedCount;
}
