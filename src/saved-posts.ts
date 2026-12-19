import crypto from 'crypto';
import { query } from './db.js';
import { logger } from './logger.js';
import { fetchLinkMetadata } from './link-preview.js';
import type { DigestPost, SourceType } from './types/index.js';

export interface SavedPostGroup {
  source: SourceType;
  posts: (DigestPost & { savedAt: string })[];
}

export async function savePost(
  postId: string,
  source: SourceType,
  digestId: string | null,
  post: DigestPost
): Promise<boolean> {
  const result = await query(
    `INSERT INTO saved_posts (id, source, digest_id, post_json, saved_at)
     VALUES ($1, $2, $3, $4::jsonb, NOW())
     ON CONFLICT (id) DO NOTHING`,
    [postId, source, digestId, JSON.stringify(post).replace(/\u0000/g, '')]
  );
  const inserted = (result.rowCount ?? 0) > 0;
  if (inserted) logger.info(`Saved post ${postId} (${source})`);
  return inserted;
}

export interface SaveLinkResult {
  post: DigestPost & { savedAt: string };
  alreadySaved: boolean;
}

/**
 * Save an arbitrary external HTTP(S) URL into `saved_posts` under source `link`.
 * Fetches Open Graph / HTML metadata on a best-effort basis and upserts so
 * re-saving an already-saved URL refreshes its metadata and bumps it to top.
 */
export async function saveLink(rawUrl: string, providedTitle?: string): Promise<SaveLinkResult> {
  const trimmed = rawUrl.trim();
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    throw new Error('Invalid URL');
  }
  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
    throw new Error('Only http and https URLs can be saved');
  }

  const meta = await fetchLinkMetadata(parsed.toString());
  const finalUrl = meta.finalUrl || parsed.toString();
  const hash = crypto.createHash('sha256').update(finalUrl).digest('hex').slice(0, 24);
  const postId = `link:${hash}`;

  const cleanProvidedTitle = providedTitle?.trim() || undefined;
  const title = cleanProvidedTitle || meta.title || meta.siteName || finalUrl;
  const now = new Date();

  const post: DigestPost = {
    postId,
    title,
    content: meta.description || '',
    url: finalUrl,
    author: meta.author || null,
    publishedAt: now,
    metadata: {
      feedTitle: meta.siteName,
      ...(meta.imageUrl ? { headerImageURL: meta.imageUrl } : {}),
    },
  };

  const jsonPayload = JSON.stringify(post).replace(/\u0000/g, '');
  const existing = await query<{ id: string }>(`SELECT id FROM saved_posts WHERE id = $1`, [postId]);
  const alreadySaved = existing.rows.length > 0;

  const { rows } = await query<{ saved_at: Date }>(
    `INSERT INTO saved_posts (id, source, digest_id, post_json, saved_at)
     VALUES ($1, 'link', NULL, $2::jsonb, NOW())
     ON CONFLICT (id) DO UPDATE SET post_json = EXCLUDED.post_json, saved_at = NOW()
     RETURNING saved_at`,
    [postId, jsonPayload]
  );

  const savedAt = new Date(rows[0]?.saved_at ?? now).toISOString();
  logger.info(`Saved link ${postId}: ${finalUrl}`);
  return {
    post: { ...post, savedAt },
    alreadySaved,
  };
}

export async function unsavePost(postId: string): Promise<boolean> {
  const result = await query(
    `DELETE FROM saved_posts WHERE id = $1`,
    [postId]
  );
  const deleted = (result.rowCount ?? 0) > 0;
  if (deleted) logger.info(`Unsaved post ${postId}`);
  return deleted;
}

export async function getSavedPosts(source?: SourceType): Promise<SavedPostGroup[]> {
  let sql = `SELECT id, source, post_json, saved_at FROM saved_posts`;
  const params: string[] = [];
  if (source) {
    sql += ` WHERE source = $1`;
    params.push(source);
  }
  sql += ` ORDER BY saved_at DESC`;

  const { rows } = await query<{ id: string; source: string; post_json: unknown; saved_at: Date }>(sql, params);

  // Group by source
  const groups = new Map<string, (DigestPost & { savedAt: string })[]>();
  for (const row of rows) {
    const post = (typeof row.post_json === 'string' ? JSON.parse(row.post_json) : row.post_json) as DigestPost;
    const entry = { ...post, savedAt: new Date(row.saved_at).toISOString() };
    const existing = groups.get(row.source) || [];
    existing.push(entry);
    groups.set(row.source, existing);
  }

  return Array.from(groups.entries()).map(([src, posts]) => ({
    source: src as SourceType,
    posts,
  }));
}

export async function getSavedPostIds(): Promise<string[]> {
  const { rows } = await query<{ id: string }>(`SELECT id FROM saved_posts`);
  return rows.map(r => r.id);
}
