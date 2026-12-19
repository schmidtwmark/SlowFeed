import { Router, Request, Response, NextFunction } from 'express';
import { loadConfig, getConfig, setConfigValues, Config } from '../config.js';
import { query } from '../db.js';
import { triggerMainPoll, triggerSourcePoll, triggerTestPoll, triggerSchedulePoll, restartScheduler, getPollStatus, getScheduleStatus } from '../scheduler.js';
import { getAllSchedules, getScheduleById, createSchedule, updateSchedule, deleteSchedule, validateScheduleInput, getNextRunTime } from '../schedules.js';
import { testBlueskyConnection, pollBluesky } from '../sources/bluesky.js';
import { testDiscordConnection, fetchGuilds, fetchChannels, pollDiscord } from '../sources/discord.js';
import { pollReddit } from '../sources/reddit.js';
import { pollYouTube, getYouTubeCookieWarning } from '../sources/youtube.js';
import { logger, getLogs, clearLogs } from '../logger.js';
import { getDigestItems, getDigestById, markDigestAsRead, markDigestAsUnread, updateScrollPosition, updateReadProgress, getDigestPosts, stripHtml, capThreadDepth } from '../digest.js';
import { savePost, saveLink, unsavePost, getSavedPosts, getSavedPostIds } from '../saved-posts.js';
import { listFeeds, addFeed, deleteFeed, updateFeed, parseOPML, addFeedsBulk, resolveFeed, looksLikeFeedURL, provisionalTitle } from '../feeds.js';
import type { ScheduleInput, SourceType, DigestPost } from '../types/index.js';
import {
  hasPasskeys,
  startRegistration,
  finishRegistration,
  startAuthentication,
  finishAuthentication,
  getCredentials,
  deleteCredential,
  renameCredential,
  getWebAuthnConfig,
} from '../webauthn.js';

import crypto from 'crypto';

const SESSION_DURATION_MS = 30 * 24 * 60 * 60 * 1000; // 30 days

function generateSessionId(): string {
  return crypto.randomBytes(32).toString('base64url');
}

function getSessionId(req: Request): string | undefined {
  // Check header first (API calls from native app)
  const headerSession = req.headers['x-session-id'] as string;
  if (headerSession) return headerSession;

  // Check cookie
  const cookieHeader = req.headers.cookie;
  if (cookieHeader) {
    const match = cookieHeader.split(';').map(c => c.trim()).find(c => c.startsWith('slowfeed_session='));
    if (match) return match.split('=')[1];
  }

  return undefined;
}

async function createSession(): Promise<string> {
  const sessionId = generateSessionId();
  const expiresAt = new Date(Date.now() + SESSION_DURATION_MS);
  await query(
    `INSERT INTO sessions (id, expires_at) VALUES ($1, $2)`,
    [sessionId, expiresAt]
  );
  return sessionId;
}

async function isValidSession(sessionId: string | undefined): Promise<boolean> {
  if (!sessionId) return false;
  const { rows } = await query<{ id: string }>(
    `SELECT id FROM sessions WHERE id = $1 AND expires_at > NOW()`,
    [sessionId]
  );
  if (rows.length === 0) return false;

  // Sliding expiry: extend session on each valid use
  await query(
    `UPDATE sessions SET expires_at = $1 WHERE id = $2`,
    [new Date(Date.now() + SESSION_DURATION_MS), sessionId]
  );
  return true;
}

async function deleteSession(sessionId: string): Promise<void> {
  await query(`DELETE FROM sessions WHERE id = $1`, [sessionId]);
}

async function cleanupExpiredSessions(): Promise<void> {
  await query(`DELETE FROM sessions WHERE expires_at < NOW()`);
}

function authMiddleware(req: Request, res: Response, next: NextFunction): void {
  const sessionId = getSessionId(req);
  isValidSession(sessionId).then(valid => {
    if (valid) {
      next();
    } else {
      res.status(401).json({ error: 'Authentication required' });
    }
  }).catch(() => {
    res.status(401).json({ error: 'Authentication required' });
  });
}

export function createApiRouter(): Router {
  const router = Router();

  // Apple App Site Association for passkey domain verification
  router.get('/.well-known/apple-app-site-association', (_req, res) => {
    const config = getWebAuthnConfig();
    // Team ID and bundle identifier for the iOS/macOS app
    const teamId = process.env.APPLE_TEAM_ID || 'C2UW47HS8X';
    const bundleId = process.env.APPLE_BUNDLE_ID || 'com.markschmidt.slowfeed-client';

    const association = {
      webcredentials: {
        apps: [`${teamId}.${bundleId}`]
      }
    };

    res.setHeader('Content-Type', 'application/json');
    res.json(association);
  });

  // Check if passkeys are set up (for first-time setup detection)
  router.get('/api/auth/setup-status', async (_req, res) => {
    try {
      const setupComplete = await hasPasskeys();
      res.json({ setupComplete });
    } catch (err) {
      logger.error('Error checking setup status:', err);
      res.status(500).json({ error: 'Failed to check setup status' });
    }
  });

  // Start passkey registration
  router.post('/api/auth/register/start', async (req, res) => {
    try {
      // If passkeys already exist, require authentication
      const passkeyExists = await hasPasskeys();
      if (passkeyExists) {
        if (!(await isValidSession(getSessionId(req)))) {
          res.status(401).json({ error: 'Authentication required to add a new passkey' });
          return;
        }
      }

      const { options, challengeId } = await startRegistration();
      res.json({ options, challengeId });
    } catch (err) {
      logger.error('Error starting registration:', err);
      res.status(500).json({ error: 'Failed to start registration' });
    }
  });

  // Finish passkey registration
  router.post('/api/auth/register/finish', async (req, res) => {
    try {
      const { challengeId, response, name } = req.body;

      if (!challengeId || !response) {
        res.status(400).json({ error: 'Missing challengeId or response' });
        return;
      }

      // If passkeys already exist, require authentication
      const passkeyExists = await hasPasskeys();
      if (passkeyExists) {
        if (!(await isValidSession(getSessionId(req)))) {
          res.status(401).json({ error: 'Authentication required' });
          return;
        }
      }

      await finishRegistration(challengeId, response, name);

      const sessionId = await createSession();

      res.cookie('slowfeed_session', sessionId, {
        httpOnly: true,
        secure: process.env.NODE_ENV === 'production',
        sameSite: 'lax',
        maxAge: SESSION_DURATION_MS,
        path: '/',
      });
      res.json({ success: true, sessionId });
    } catch (err) {
      const message = err instanceof Error ? err.message : 'Registration failed';
      logger.error('Registration error:', err);
      res.status(400).json({ error: message });
    }
  });

  // Start passkey authentication (login)
  router.post('/api/auth/login/start', async (_req, res) => {
    try {
      const passkeyExists = await hasPasskeys();
      if (!passkeyExists) {
        res.status(400).json({ error: 'No passkeys registered. Please set up a passkey first.' });
        return;
      }

      const { options, challengeId } = await startAuthentication();
      res.json({ options, challengeId });
    } catch (err) {
      logger.error('Error starting authentication:', err);
      res.status(500).json({ error: 'Failed to start authentication' });
    }
  });

  // Finish passkey authentication (login)
  router.post('/api/auth/login/finish', async (req, res) => {
    try {
      const { challengeId, response } = req.body;

      if (!challengeId || !response) {
        res.status(400).json({ error: 'Missing challengeId or response' });
        return;
      }

      await finishAuthentication(challengeId, response);

      const sessionId = await createSession();

      res.cookie('slowfeed_session', sessionId, {
        httpOnly: true,
        secure: process.env.NODE_ENV === 'production',
        sameSite: 'lax',
        maxAge: SESSION_DURATION_MS,
        path: '/',
      });
      res.json({ success: true, sessionId });
    } catch (err) {
      const message = err instanceof Error ? err.message : 'Authentication failed';
      logger.error('Authentication error:', err);
      res.status(401).json({ error: message });
    }
  });

  // Logout endpoint
  router.post('/api/logout', async (req, res) => {
    const sid = getSessionId(req);
    if (sid) {
      await deleteSession(sid);
    }
    res.clearCookie('slowfeed_session', { path: '/' });
    res.json({ success: true });
  });

  // Check auth status
  router.get('/api/auth/status', async (req, res) => {
    const valid = await isValidSession(getSessionId(req));
    res.json({ authenticated: valid });
  });

  // Get WebAuthn configuration (for debugging)
  router.get('/api/auth/webauthn-config', (_req, res) => {
    res.json(getWebAuthnConfig());
  });

  // Protected routes below
  router.use('/api', authMiddleware);

  // Passkey management endpoints (protected)
  router.get('/api/passkeys', async (_req, res) => {
    try {
      const credentials = await getCredentials();
      // Return safe version without public keys
      const safeCredentials = credentials.map((cred) => ({
        id: cred.id,
        name: cred.name,
        deviceType: cred.deviceType,
        backedUp: cred.backedUp,
        createdAt: cred.createdAt,
        lastUsedAt: cred.lastUsedAt,
      }));
      res.json(safeCredentials);
    } catch (err) {
      logger.error('Error fetching passkeys:', err);
      res.status(500).json({ error: 'Failed to fetch passkeys' });
    }
  });

  router.delete('/api/passkeys/:id', async (req, res) => {
    try {
      const { id } = req.params;
      const deleted = await deleteCredential(id);
      if (deleted) {
        res.json({ success: true });
      } else {
        res.status(404).json({ error: 'Passkey not found' });
      }
    } catch (err) {
      const message = err instanceof Error ? err.message : 'Failed to delete passkey';
      logger.error('Error deleting passkey:', err);
      res.status(400).json({ error: message });
    }
  });

  router.patch('/api/passkeys/:id', async (req, res) => {
    try {
      const { id } = req.params;
      const { name } = req.body;
      if (!name || typeof name !== 'string') {
        res.status(400).json({ error: 'Name is required' });
        return;
      }
      const updated = await renameCredential(id, name);
      if (updated) {
        res.json({ success: true });
      } else {
        res.status(404).json({ error: 'Passkey not found' });
      }
    } catch (err) {
      logger.error('Error renaming passkey:', err);
      res.status(500).json({ error: 'Failed to rename passkey' });
    }
  });

  // ========================================
  // Native App API Endpoints
  // ========================================

  // List all digests with optional source filter
  router.get('/api/digests', async (req, res) => {
    try {
      const source = req.query.source as SourceType | undefined;
      const digests = await getDigestItems(source);

      // Return without HTML content for listing (lighter payload)
      const digestList = digests.map(d => ({
        id: d.id,
        source: d.source,
        title: d.title,
        postCount: d.post_count,
        pollRunId: d.poll_run_id,
        pollRunName: d.poll_run_name,
        publishedAt: d.published_at,
        readAt: d.read_at,
        readProgress: d.read_progress,
      }));

      res.json(digestList);
    } catch (err) {
      logger.error('Error fetching digests:', err);
      res.status(500).json({ error: 'Failed to fetch digests' });
    }
  });

  /**
   * Full-text search across every post in every digest. Optional
   * `source` filter scopes results to a single source. Matches are
   * substring (ILIKE) on each post's title + content. Returns up to
   * 100 most-recent matching posts with their digest context so the
   * client can navigate straight to the right digest.
   */
  router.get('/api/posts/search', async (req, res) => {
    try {
      const q = typeof req.query.q === 'string' ? req.query.q.trim() : '';
      const source = typeof req.query.source === 'string' ? req.query.source : null;
      if (q.length < 2) {
        res.json({ results: [] });
        return;
      }
      const pattern = '%' + q.replace(/[\\%_]/g, m => '\\' + m) + '%';
      const params: unknown[] = [pattern];
      let sourceClause = '';
      if (source && ['reddit', 'bluesky', 'youtube', 'discord', 'mastodon', 'rss'].includes(source)) {
        params.push(source);
        sourceClause = ' AND d.source = $2';
      }
      // jsonb_array_elements unrolls posts_json into one row per post;
      // match title, content, author, OCR text, quoted post, replies, and Discord embeds.
      const sql = `
        SELECT
          d.id AS digest_id,
          d.source,
          d.published_at,
          d.poll_run_id,
          p->>'postId' AS post_id,
          p->>'title' AS title,
          p->>'content' AS content,
          p->>'author' AS author,
          p->>'url' AS url,
          p AS post
        FROM digest_items d,
             jsonb_array_elements(COALESCE(d.posts_json, '[]'::jsonb)) p
        WHERE (
          COALESCE(p->>'title','') ILIKE $1 ESCAPE '\\'
          OR COALESCE(p->>'content','') ILIKE $1 ESCAPE '\\'
          OR COALESCE(p->>'author','') ILIKE $1 ESCAPE '\\'
          OR COALESCE(p->'metadata'->>'ocrText','') ILIKE $1 ESCAPE '\\'
          OR COALESCE(p->'quotedPost'->>'title','') ILIKE $1 ESCAPE '\\'
          OR COALESCE(p->'quotedPost'->>'content','') ILIKE $1 ESCAPE '\\'
          OR COALESCE(p->'quotedPost'->>'author','') ILIKE $1 ESCAPE '\\'
          OR COALESCE(p->'quotedPost'->'metadata'->>'ocrText','') ILIKE $1 ESCAPE '\\'
          OR EXISTS (
            SELECT 1 FROM jsonb_array_elements(COALESCE(p->'embeds', '[]'::jsonb)) e
            WHERE COALESCE(e->>'title','') ILIKE $1 ESCAPE '\\'
               OR COALESCE(e->>'description','') ILIKE $1 ESCAPE '\\'
               OR COALESCE(e->>'text','') ILIKE $1 ESCAPE '\\'
               OR COALESCE(e->>'author','') ILIKE $1 ESCAPE '\\'
          )
          OR EXISTS (
            SELECT 1 FROM jsonb_array_elements(COALESCE(p->'replies', '[]'::jsonb)) r
            WHERE COALESCE(r->>'title','') ILIKE $1 ESCAPE '\\'
               OR COALESCE(r->>'content','') ILIKE $1 ESCAPE '\\'
               OR COALESCE(r->>'author','') ILIKE $1 ESCAPE '\\'
               OR COALESCE(r->'metadata'->>'ocrText','') ILIKE $1 ESCAPE '\\'
               OR COALESCE(r::text,'') ILIKE $1 ESCAPE '\\'
          )
        )${sourceClause}
        ORDER BY d.published_at DESC
        LIMIT 100
      `;
      const { rows } = await query<{
        digest_id: string;
        source: string;
        published_at: Date;
        poll_run_id: number | null;
        post_id: string;
        title: string;
        content: string | null;
        author: string | null;
        url: string | null;
        post: DigestPost;
      }>(sql, params);
      const results = rows.map(r => {
        // Ship the whole stored post so the client can render a search hit
        // with the same card as the digest list (media, links, avatar,
        // flair, thread replies). The flat title/snippet/author/url fields
        // are kept for older clients.
        let post = r.post ?? null;
        if (post) {
          // Same treatment the digest-detail route gives posts, so a hit
          // renders identically there and here: strip residual HTML from
          // pre-posts_json digests, and bound reply nesting (Foundation's
          // JSON decoder rejects documents nested past 512 levels).
          post = { ...post, content: post.content ? stripHtml(post.content) : post.content };
          capThreadDepth([post]);
        }
        return {
          digestId: r.digest_id,
          source: r.source,
          publishedAt: r.published_at,
          pollRunId: r.poll_run_id,
          postId: r.post_id,
          title: r.title,
          snippet: (r.content ?? '').slice(0, 280),
          author: r.author,
          url: r.url,
          post,
        };
      });
      res.json({ results });
    } catch (err) {
      logger.error('Error searching posts:', err);
      res.status(500).json({ error: 'Failed to search posts' });
    }
  });

  // Get single digest with structured post data
  router.get('/api/digests/:id', async (req, res) => {
    try {
      const { id } = req.params;
      const digest = await getDigestById(id);

      if (!digest) {
        res.status(404).json({ error: 'Digest not found' });
        return;
      }

      const { content, posts_json, ...digestWithoutHtml } = digest;
      let posts: DigestPost[] = posts_json || [];

      // Fallback for digests created before posts_json was added
      if (posts.length === 0) {
        const minimalPosts = await getDigestPosts(id);
        posts = minimalPosts.map(p => ({
          postId: p.postId,
          title: p.title ?? 'Untitled',
          content: '',
          url: '',
          author: null,
          publishedAt: digest.published_at,
        }));
      }

      // Strip any residual HTML from post content (old digests may have HTML)
      posts = posts.map(p => ({
        ...p,
        content: p.content ? stripHtml(p.content) : p.content,
      }));

      // Bound reply-tree nesting on the way out too: digests stored
      // before capThreadDepth existed can exceed Foundation's 512-level
      // JSON nesting limit and fail to decode in the client.
      capThreadDepth(posts);

      res.json({
        ...digestWithoutHtml,
        posts,
      });
    } catch (err) {
      logger.error('Error fetching digest:', err);
      res.status(500).json({ error: 'Failed to fetch digest' });
    }
  });

  // Mark digest as read
  router.post('/api/digests/:id/read', async (req, res) => {
    try {
      const { id } = req.params;
      const updated = await markDigestAsRead(id);

      if (updated) {
        res.json({ success: true });
      } else {
        // May already be read or not found - still return success
        res.json({ success: true, alreadyRead: true });
      }
    } catch (err) {
      logger.error('Error marking digest as read:', err);
      res.status(500).json({ error: 'Failed to mark digest as read' });
    }
  });

  // Mark digest as unread
  router.delete('/api/digests/:id/read', async (req, res) => {
    try {
      const { id } = req.params;
      await markDigestAsUnread(id);
      res.json({ success: true });
    } catch (err) {
      logger.error('Error marking digest as unread:', err);
      res.status(500).json({ error: 'Failed to mark digest as unread' });
    }
  });

  // Update scroll position (last read post) for a digest
  router.put('/api/digests/:id/scroll-position', async (req, res) => {
    try {
      const { id } = req.params;
      const { postId } = req.body;
      if (!postId || typeof postId !== 'string') {
        res.status(400).json({ error: 'postId is required' });
        return;
      }
      await updateScrollPosition(id, postId);
      res.json({ success: true });
    } catch (err) {
      logger.error('Error updating scroll position:', err);
      res.status(500).json({ error: 'Failed to update scroll position' });
    }
  });

  // Update read progress (0–1) for a digest. Reaching the end (~1.0)
  // marks it fully read server-side.
  router.put('/api/digests/:id/read-progress', async (req, res) => {
    try {
      const { id } = req.params;
      const progress = typeof req.body?.progress === 'number' ? req.body.progress : NaN;
      if (!Number.isFinite(progress)) {
        res.status(400).json({ error: 'progress (number) is required' });
        return;
      }
      await updateReadProgress(id, progress);
      res.json({ success: true });
    } catch (err) {
      logger.error('Error updating read progress:', err);
      res.status(500).json({ error: 'Failed to update read progress' });
    }
  });

  // Get available sources and their enabled status
  router.get('/api/sources', async (_req, res) => {
    try {
      const config = await loadConfig();
      const sources = [
        { id: 'reddit', name: 'Reddit', enabled: config.reddit_enabled },
        { id: 'bluesky', name: 'Bluesky', enabled: config.bluesky_enabled },
        { id: 'youtube', name: 'YouTube', enabled: config.youtube_enabled },
        { id: 'discord', name: 'Discord', enabled: config.discord_enabled },
        { id: 'mastodon', name: 'Mastodon', enabled: config.mastodon_enabled },
        { id: 'rss', name: 'RSS', enabled: config.rss_enabled },
      ];
      res.json(sources);
    } catch (err) {
      logger.error('Error fetching sources:', err);
      res.status(500).json({ error: 'Failed to fetch sources' });
    }
  });

  // Get configuration
  router.get('/api/config', async (_req, res) => {
    try {
      const config = await loadConfig();
      // Don't send secrets to the client (but keep feed_token visible)
      const safeConfig = {
        ...config,
        bluesky_app_password: config.bluesky_app_password ? '••••••••' : '',
        discord_token: config.discord_token ? '••••••••' : '',
        youtube_cookies: config.youtube_cookies ? '••••••••' : '',
        reddit_cookies: config.reddit_cookies ? '••••••••' : '',
        mastodon_access_token: config.mastodon_access_token ? '••••••••' : '',
      };
      // Remove legacy password field if present
      delete (safeConfig as Record<string, unknown>).ui_password;
      res.json(safeConfig);
    } catch (err) {
      logger.error('Error fetching config:', err);
      res.status(500).json({ error: 'Failed to fetch config' });
    }
  });

  // Update configuration
  router.post('/api/config', async (req, res) => {
    try {
      const updates: Partial<Config> = {};

      // Validate and sanitize inputs
      // Note: poll_interval_hours is deprecated, use poll_schedules instead
      const allowedKeys: (keyof Config)[] = [
        'bluesky_enabled',
        'bluesky_handle',
        'bluesky_app_password',
        'bluesky_top_n',
        'youtube_enabled',
        'youtube_cookies',
        'reddit_enabled',
        'reddit_cookies',
        'reddit_top_n',
        'discord_enabled',
        'discord_token',
        'discord_channels',
        'discord_top_n',
        'mastodon_enabled',
        'mastodon_instance_url',
        'mastodon_access_token',
        'mastodon_top_n',
        'rss_enabled',
        'ocr_enabled',
        'feed_ttl_days',
        // ui_password removed - using passkeys for authentication now
      ];

      for (const key of allowedKeys) {
        if (key in req.body && req.body[key] !== '••••••••') {
          updates[key] = req.body[key];
        }
      }

      await setConfigValues(updates);
      await restartScheduler();

      res.json({ success: true });
    } catch (err) {
      logger.error('Error updating config:', err);
      res.status(500).json({ error: 'Failed to update config' });
    }
  });

  // Get dashboard stats - optimized with single query for counts
  router.get('/api/stats', async (_req, res) => {
    try {
      // Combined query: get source counts and total in one query using ROLLUP
      const { rows: countRows } = await query<{ source: string | null; count: string }>(
        `SELECT source, COUNT(*) as count FROM digest_items GROUP BY ROLLUP(source)`
      );

      // Parse counts - row with NULL source is the total
      const sourceCounts: Record<string, number> = {};
      let totalItems = 0;
      for (const row of countRows) {
        if (row.source === null) {
          totalItems = parseInt(row.count, 10);
        } else {
          sourceCounts[row.source] = parseInt(row.count, 10);
        }
      }

      // Get recent digests (without full content for speed)
      const { rows: recentItems } = await query<{
        id: string;
        source: string;
        title: string;
        post_count: number;
        published_at: Date;
      }>(
        `SELECT id, source, title, post_count, published_at
         FROM digest_items
         ORDER BY created_at DESC
         LIMIT 20`
      );

      res.json({
        sourceCounts,
        totalItems,
        recentItems,
      });
    } catch (err) {
      logger.error('Error fetching stats:', err);
      res.status(500).json({ error: 'Failed to fetch stats' });
    }
  });

  // Trigger manual poll
  router.post('/api/poll', async (req, res) => {
    try {
      const source = (req.body?.source || req.query?.source) as string | undefined;

      if (source && ['reddit', 'bluesky', 'youtube', 'discord', 'mastodon', 'rss'].includes(source)) {
        await triggerSourcePoll(source as SourceType);
      } else {
        await triggerMainPoll();
      }

      res.json({ success: true });
    } catch (err) {
      const message = err instanceof Error ? err.message : String(err);
      const stack = err instanceof Error ? err.stack : undefined;
      logger.error(`Error triggering poll: ${message}`);
      if (stack) logger.error(stack);
      res.status(500).json({ error: message });
    }
  });

  // Test poll (dry run) - returns posts without persisting
  router.post('/api/poll/test', async (req, res) => {
    try {
      const source = (req.query.source || req.body?.source) as string;

      if (!source || !['reddit', 'bluesky', 'youtube', 'discord', 'mastodon', 'rss'].includes(source)) {
        res.status(400).json({ error: 'Valid source parameter required (reddit, bluesky, youtube, discord, mastodon)' });
        return;
      }

      const posts = await triggerTestPoll(source as SourceType);
      const warning = source === 'youtube' ? getYouTubeCookieWarning() : undefined;
      res.json({ source, postCount: posts.length, posts, ...(warning ? { warning } : {}) });
    } catch (err) {
      const message = err instanceof Error ? err.message : String(err);
      const stack = err instanceof Error ? err.stack : undefined;
      logger.error(`Test poll failed: ${message}`, { stack });
      res.status(500).json({ error: message });
    }
  });

  // OAuth status endpoints
  router.get('/api/oauth/status', async (_req, res) => {
    try {
      const { rows } = await query<{ service: string; expires_at: Date | null }>(
        'SELECT service, expires_at FROM oauth_tokens'
      );

      const status: Record<string, { connected: boolean; expiresAt: Date | null }> = {
        reddit: { connected: false, expiresAt: null },
        google: { connected: false, expiresAt: null },
      };

      for (const row of rows) {
        if (row.service in status) {
          status[row.service] = {
            connected: true,
            expiresAt: row.expires_at,
          };
        }
      }

      res.json(status);
    } catch (err) {
      logger.error('Error fetching OAuth status:', err);
      res.status(500).json({ error: 'Failed to fetch OAuth status' });
    }
  });

  // Get poll status for all sources
  router.get('/api/poll/status', (_req, res) => {
    const status = getPollStatus();
    const result: Record<string, unknown> = {};

    for (const [source, data] of status) {
      result[source] = {
        lastPoll: data.lastPoll?.toISOString() || null,
        lastError: data.lastError,
        isPolling: data.isPolling,
      };
    }

    res.json(result);
  });

  // Test Bluesky connection
  router.post('/api/bluesky/test', async (_req, res) => {
    try {
      const result = await testBlueskyConnection();
      res.json(result);
    } catch (err) {
      logger.error('Error testing Bluesky connection:', err);
      res.status(500).json({ success: false, error: 'Test failed' });
    }
  });

  // Test Discord connection
  router.post('/api/discord/test', async (_req, res) => {
    try {
      const result = await testDiscordConnection();
      res.json(result);
    } catch (err) {
      logger.error('Error testing Discord connection:', err);
      res.status(500).json({ success: false, error: 'Test failed' });
    }
  });

  // Get Discord guilds (servers)
  router.get('/api/discord/guilds', async (_req, res) => {
    try {
      const guilds = await fetchGuilds();
      res.json(guilds);
    } catch (err) {
      logger.error('Error fetching Discord guilds:', err);
      const errorMessage = err instanceof Error ? err.message : 'Failed to fetch guilds';
      res.status(500).json({ error: errorMessage });
    }
  });

  // Get Discord channels for a guild
  router.get('/api/discord/channels/:guildId', async (req, res) => {
    try {
      const { guildId } = req.params;
      const channels = await fetchChannels(guildId);
      res.json(channels);
    } catch (err) {
      logger.error('Error fetching Discord channels:', err);
      const errorMessage = err instanceof Error ? err.message : 'Failed to fetch channels';
      res.status(500).json({ error: errorMessage });
    }
  });

  // ---- RSS ----
  // List subscribed feeds.
  router.get('/api/rss/feeds', async (_req, res) => {
    try {
      res.json(await listFeeds());
    } catch (err) {
      logger.error('Error listing RSS feeds:', err);
      res.status(500).json({ error: 'Failed to list feeds' });
    }
  });

  // Add a single feed by URL. The URL may be a site homepage rather than a
  // raw feed URL — `resolveFeed` discovers the actual feed (via the page's
  // `<link rel="alternate">` or common feed paths) and parses it so we can
  // derive the title/site. Returns 422 if no feed can be found.
  router.post('/api/rss/feeds', async (req, res) => {
    try {
      const url = typeof req.body?.url === 'string' ? req.body.url.trim() : '';
      if (!url) {
        res.status(400).json({ error: 'url is required' });
        return;
      }

      const userTitle = typeof req.body?.title === 'string' ? req.body.title.trim() : '';

      let resolved;
      try {
        resolved = await resolveFeed(url);
      } catch (err) {
        const msg = err instanceof Error ? err.message : String(err);
        // A slow or rate-limiting host (e.g. kill-the-newsletter.com) can stall
        // the fetch. If the URL itself looks like a direct feed, save it anyway
        // with a placeholder title — the next scheduled poll fetches it and
        // upgrades the title — so a flaky host doesn't block subscribing.
        if (looksLikeFeedURL(url)) {
          logger.warn(`Resolve failed for ${url} (${msg}); saving as direct feed`);
          const feed = await addFeed(url, userTitle || provisionalTitle(url));
          res.json(feed);
          return;
        }
        logger.warn(`Failed to resolve feed for ${url}: ${msg}`);
        res.status(422).json({ error: `Couldn't find a feed at that URL: ${msg}` });
        return;
      }

      const title = userTitle || (resolved.parsed.title || '').trim() || resolved.feedUrl;
      const siteUrl = resolved.parsed.link || undefined;
      const feed = await addFeed(resolved.feedUrl, title, siteUrl);
      res.json(feed);
    } catch (err) {
      logger.error('Error adding RSS feed:', err);
      res.status(500).json({ error: 'Failed to add feed' });
    }
  });

  router.delete('/api/rss/feeds/:id', async (req, res) => {
    try {
      const id = parseInt(req.params.id, 10);
      if (!Number.isFinite(id)) {
        res.status(400).json({ error: 'Invalid id' });
        return;
      }
      const deleted = await deleteFeed(id);
      if (!deleted) {
        res.status(404).json({ error: 'Feed not found' });
        return;
      }
      res.json({ success: true });
    } catch (err) {
      logger.error('Error deleting RSS feed:', err);
      res.status(500).json({ error: 'Failed to delete feed' });
    }
  });

  router.patch('/api/rss/feeds/:id', async (req, res) => {
    try {
      const id = parseInt(req.params.id, 10);
      if (!Number.isFinite(id)) {
        res.status(400).json({ error: 'Invalid id' });
        return;
      }
      const patch: { title?: string; enabled?: boolean } = {};
      if (typeof req.body?.title === 'string') patch.title = req.body.title.trim();
      if (typeof req.body?.enabled === 'boolean') patch.enabled = req.body.enabled;
      const updated = await updateFeed(id, patch);
      if (!updated) {
        res.status(404).json({ error: 'Feed not found' });
        return;
      }
      res.json(updated);
    } catch (err) {
      logger.error('Error updating RSS feed:', err);
      res.status(500).json({ error: 'Failed to update feed' });
    }
  });

  // Dry-run a feed URL. Fetches and parses the URL but does NOT persist
  // anything — used by the client to preview what items a feed will
  // produce before the user commits to subscribing.
  router.post('/api/rss/feeds/test', async (req, res) => {
    try {
      const url = typeof req.body?.url === 'string' ? req.body.url.trim() : '';
      if (!url) {
        res.status(400).json({ error: 'url is required' });
        return;
      }

      let resolved;
      try {
        resolved = await resolveFeed(url);
      } catch (err) {
        const msg = err instanceof Error ? err.message : String(err);
        res.status(422).json({ error: `Failed to fetch or parse feed: ${msg}` });
        return;
      }
      const parsed = resolved.parsed;

      const items = (parsed.items ?? []).slice(0, 10).map((item) => {
        const snippet = (item.contentSnippet || item.content || '').trim();
        const rawDate = item.isoDate || item.pubDate;
        const parsedDate = rawDate ? new Date(rawDate) : null;
        return {
          title: (item.title || '').trim() || '(untitled)',
          snippet: snippet.length > 280 ? snippet.slice(0, 277) + '…' : snippet,
          url: item.link || null,
          publishedAt: parsedDate && !isNaN(parsedDate.getTime()) ? parsedDate.toISOString() : null,
        };
      });

      res.json({
        feedUrl: resolved.feedUrl,
        title: (parsed.title || '').trim() || resolved.feedUrl,
        siteUrl: parsed.link || null,
        description: (parsed.description || '').trim() || null,
        itemCount: parsed.items?.length ?? 0,
        items,
      });
    } catch (err) {
      logger.error('Error testing RSS feed:', err);
      res.status(500).json({ error: 'Failed to test feed' });
    }
  });

  // OPML import. Body is the OPML XML text; we accept it either as
  // `application/xml`/`text/xml` (raw) or as `{ opml: "..." }` JSON to keep
  // the iOS DocumentPicker → fetch path simple.
  router.post('/api/rss/feeds/import-opml', async (req, res) => {
    try {
      let opml: string;
      if (typeof req.body === 'string') {
        opml = req.body;
      } else if (typeof req.body?.opml === 'string') {
        opml = req.body.opml;
      } else {
        res.status(400).json({ error: 'OPML body required' });
        return;
      }
      const entries = parseOPML(opml);
      if (entries.length === 0) {
        res.status(400).json({ error: 'No feeds found in OPML' });
        return;
      }
      const result = await addFeedsBulk(entries);
      res.json({ ...result, total: entries.length });
    } catch (err) {
      logger.error('Error importing OPML:', err);
      res.status(500).json({ error: 'Failed to import OPML' });
    }
  });

  // Get logs
  router.get('/api/logs', (req, res) => {
    const limit = req.query.limit ? parseInt(req.query.limit as string, 10) : undefined;
    const logs = getLogs(limit);
    res.json(logs);
  });

  // Clear logs
  router.post('/api/logs/clear', (_req, res) => {
    clearLogs();
    logger.info('Logs cleared');
    res.json({ success: true });
  });

  // === Data Management Endpoints ===

  // Clear seen posts and digests for a specific source
  router.delete('/api/data/:source', async (req, res) => {
    try {
      const source = req.params.source;
      const validSources = ['reddit', 'bluesky', 'youtube', 'discord', 'mastodon', 'rss'];

      if (!validSources.includes(source)) {
        res.status(400).json({ error: 'Invalid source' });
        return;
      }

      // Delete digests for this source
      const digestResult = await query(
        'DELETE FROM digest_items WHERE source = $1',
        [source]
      );

      // Delete seen posts for this source
      const seenResult = await query(
        'DELETE FROM seen_posts WHERE source = $1',
        [source]
      );

      const digestsDeleted = digestResult.rowCount ?? 0;
      const postsDeleted = seenResult.rowCount ?? 0;

      logger.info(`Cleared ${source} data: ${digestsDeleted} digests, ${postsDeleted} seen posts`);

      res.json({
        success: true,
        digestsDeleted,
        postsDeleted,
      });
    } catch (err) {
      logger.error('Error clearing source data:', err);
      res.status(500).json({ error: 'Failed to clear data' });
    }
  });

  // Clear all data for all sources
  router.delete('/api/data', async (_req, res) => {
    try {
      const digestResult = await query('DELETE FROM digest_items');
      const seenResult = await query('DELETE FROM seen_posts');

      const digestsDeleted = digestResult.rowCount ?? 0;
      const postsDeleted = seenResult.rowCount ?? 0;

      logger.info(`Cleared all data: ${digestsDeleted} digests, ${postsDeleted} seen posts`);

      res.json({
        success: true,
        digestsDeleted,
        postsDeleted,
      });
    } catch (err) {
      logger.error('Error clearing all data:', err);
      res.status(500).json({ error: 'Failed to clear data' });
    }
  });

  // === Test Fetch Endpoints (fetch without deduplication) ===

  // Test fetch for any source
  router.post('/api/test/:source', async (req, res) => {
    const source = req.params.source;
    const validSources = ['reddit', 'bluesky', 'youtube', 'discord', 'mastodon', 'rss'];

    if (!validSources.includes(source)) {
      res.status(400).json({ error: 'Invalid source' });
      return;
    }

    try {
      let posts: Awaited<ReturnType<typeof pollReddit>> = [];
      switch (source) {
        case 'reddit':
          posts = await pollReddit();
          break;
        case 'bluesky':
          posts = await pollBluesky();
          break;
        case 'youtube':
          posts = await pollYouTube();
          break;
        case 'discord':
          posts = await pollDiscord();
          break;
      }

      res.json({
        success: true,
        source,
        count: posts.length,
        posts: posts.map(p => ({
          postId: p.postId,
          title: p.title,
          author: p.author,
          url: p.url,
          publishedAt: p.publishedAt,
          contentPreview: p.content.substring(0, 500) + (p.content.length > 500 ? '...' : ''),
        })),
      });
    } catch (err) {
      logger.error(`Error testing ${source}:`, err);
      const errorMessage = err instanceof Error ? err.message : 'Test fetch failed';
      res.status(500).json({ success: false, error: errorMessage });
    }
  });

  // === Schedule CRUD Endpoints ===

  // Get all schedules
  router.get('/api/schedules', async (_req, res) => {
    try {
      const schedules = await getAllSchedules();
      const scheduleStatusMap = getScheduleStatus();

      // Add status info to each schedule
      const schedulesWithStatus = schedules.map(schedule => ({
        ...schedule,
        nextRun: getNextRunTime(schedule)?.toISOString() || null,
        lastRun: scheduleStatusMap.get(schedule.id)?.lastRun?.toISOString() || null,
        isRunning: scheduleStatusMap.get(schedule.id)?.isRunning || false,
      }));

      res.json(schedulesWithStatus);
    } catch (err) {
      logger.error('Error fetching schedules:', err);
      res.status(500).json({ error: 'Failed to fetch schedules' });
    }
  });

  // Create a new schedule
  router.post('/api/schedules', async (req, res) => {
    try {
      const input: ScheduleInput = {
        name: req.body.name,
        days_of_week: req.body.days_of_week,
        time_of_day: req.body.time_of_day,
        timezone: req.body.timezone,
        sources: req.body.sources,
        enabled: req.body.enabled ?? true,
      };

      // Validate input
      const errors = validateScheduleInput(input);
      if (errors.length > 0) {
        res.status(400).json({ error: errors.join(', ') });
        return;
      }

      const schedule = await createSchedule(input);

      // Restart scheduler to pick up new schedule
      await restartScheduler();

      res.json(schedule);
    } catch (err) {
      logger.error('Error creating schedule:', err);
      res.status(500).json({ error: 'Failed to create schedule' });
    }
  });

  // Update a schedule
  router.put('/api/schedules/:id', async (req, res) => {
    try {
      const id = parseInt(req.params.id, 10);
      if (isNaN(id)) {
        res.status(400).json({ error: 'Invalid schedule ID' });
        return;
      }

      const existing = await getScheduleById(id);
      if (!existing) {
        res.status(404).json({ error: 'Schedule not found' });
        return;
      }

      const input: Partial<ScheduleInput> = {};

      if (req.body.name !== undefined) input.name = req.body.name;
      if (req.body.days_of_week !== undefined) input.days_of_week = req.body.days_of_week;
      if (req.body.time_of_day !== undefined) input.time_of_day = req.body.time_of_day;
      if (req.body.timezone !== undefined) input.timezone = req.body.timezone;
      if (req.body.sources !== undefined) input.sources = req.body.sources;
      if (req.body.enabled !== undefined) input.enabled = req.body.enabled;

      const merged: ScheduleInput = {
        name: input.name ?? existing.name,
        days_of_week: input.days_of_week ?? existing.days_of_week,
        time_of_day: input.time_of_day ?? existing.time_of_day,
        timezone: input.timezone ?? existing.timezone,
        sources: input.sources ?? existing.sources,
        enabled: input.enabled ?? existing.enabled,
      };
      const errors = validateScheduleInput(merged);
      if (errors.length > 0) {
        res.status(400).json({ error: errors.join(', ') });
        return;
      }

      const schedule = await updateSchedule(id, input);

      if (!schedule) {
        res.status(404).json({ error: 'Schedule not found' });
        return;
      }

      // Restart scheduler to pick up changes
      await restartScheduler();

      res.json(schedule);
    } catch (err) {
      logger.error('Error updating schedule:', err);
      res.status(500).json({ error: 'Failed to update schedule' });
    }
  });

  // Delete a schedule
  router.delete('/api/schedules/:id', async (req, res) => {
    try {
      const id = parseInt(req.params.id, 10);
      if (isNaN(id)) {
        res.status(400).json({ error: 'Invalid schedule ID' });
        return;
      }

      const deleted = await deleteSchedule(id);

      if (!deleted) {
        res.status(404).json({ error: 'Schedule not found' });
        return;
      }

      // Restart scheduler to remove the schedule
      await restartScheduler();

      res.json({ success: true });
    } catch (err) {
      logger.error('Error deleting schedule:', err);
      res.status(500).json({ error: 'Failed to delete schedule' });
    }
  });

  // Manually run a schedule
  router.post('/api/schedules/:id/run', async (req, res) => {
    try {
      const id = parseInt(req.params.id, 10);
      if (isNaN(id)) {
        res.status(400).json({ error: 'Invalid schedule ID' });
        return;
      }

      await triggerSchedulePoll(id);
      res.json({ success: true });
    } catch (err) {
      logger.error('Error running schedule:', err);
      const errorMessage = err instanceof Error ? err.message : 'Failed to run schedule';
      res.status(500).json({ error: errorMessage });
    }
  });

  // --- Saved Posts ---

  router.get('/api/saved-posts', async (req, res) => {
    try {
      const source = req.query.source as SourceType | undefined;
      const groups = await getSavedPosts(source);
      res.json(groups);
    } catch (err) {
      logger.error('Error fetching saved posts:', err);
      res.status(500).json({ error: 'Failed to fetch saved posts' });
    }
  });

  router.get('/api/saved-posts/ids', async (_req, res) => {
    try {
      const ids = await getSavedPostIds();
      res.json({ ids });
    } catch (err) {
      logger.error('Error fetching saved post IDs:', err);
      res.status(500).json({ error: 'Failed to fetch saved post IDs' });
    }
  });

  router.post('/api/saved-posts', async (req, res) => {
    try {
      const { postId, source, digestId, post } = req.body;
      if (!postId || !source || !post) {
        res.status(400).json({ error: 'Missing required fields: postId, source, post' });
        return;
      }
      const inserted = await savePost(postId, source, digestId || null, post);
      if (!inserted) {
        res.status(409).json({ error: 'Post already saved' });
        return;
      }
      res.json({ success: true });
    } catch (err) {
      logger.error('Error saving post:', err);
      res.status(500).json({ error: 'Failed to save post' });
    }
  });

  // Save an external URL (from the Share Sheet or Paste Link toolbar action).
  // Fetches page metadata server-side and stores it in saved_posts as source 'link'.
  router.post('/api/saved-posts/link', async (req, res) => {
    try {
      const rawUrl = typeof req.body?.url === 'string' ? req.body.url.trim() : '';
      const rawTitle = typeof req.body?.title === 'string' ? req.body.title.trim() : undefined;
      if (!rawUrl) {
        res.status(400).json({ error: 'url is required' });
        return;
      }
      const result = await saveLink(rawUrl, rawTitle);
      res.json({ success: true, alreadySaved: result.alreadySaved, post: result.post });
    } catch (err) {
      const message = err instanceof Error ? err.message : 'Failed to save link';
      const status = message === 'Invalid URL' || message.startsWith('Only http') ? 400 : 500;
      logger.error(`Error saving link: ${message}`);
      res.status(status).json({ error: message });
    }
  });

  // Support both query param (`DELETE /api/saved-posts?postId=...`) for URL
  // GUIDs (RSS posts whose postId contains slashes) and legacy `:postId`.
  router.delete('/api/saved-posts', async (req, res) => {
    try {
      const postId = typeof req.query.postId === 'string' ? req.query.postId : '';
      if (!postId) {
        res.status(400).json({ error: 'postId query parameter is required' });
        return;
      }
      const deleted = await unsavePost(postId);
      if (!deleted) {
        res.status(404).json({ error: 'Saved post not found' });
        return;
      }
      res.json({ success: true });
    } catch (err) {
      logger.error('Error unsaving post:', err);
      res.status(500).json({ error: 'Failed to unsave post' });
    }
  });

  router.delete('/api/saved-posts/:postId', async (req, res) => {
    try {
      const deleted = await unsavePost(req.params.postId);
      if (!deleted) {
        res.status(404).json({ error: 'Saved post not found' });
        return;
      }
      res.json({ success: true });
    } catch (err) {
      logger.error('Error unsaving post:', err);
      res.status(500).json({ error: 'Failed to unsave post' });
    }
  });


  return router;
}
