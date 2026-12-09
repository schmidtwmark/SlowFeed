import crypto from 'crypto';
import { query } from './db.js';
import { encrypt, decrypt } from './oauth.js';
import { logger } from './logger.js';

const ENCRYPTED_PREFIX = 'enc:v1:';
const SECRET_CONFIG_KEYS = new Set<keyof Config>([
  'bluesky_app_password',
  'youtube_cookies',
  'reddit_cookies',
  'discord_token',
  'mastodon_access_token',
]);

function encodeSecretValue(key: keyof Config, value: unknown): unknown {
  if (!SECRET_CONFIG_KEYS.has(key) || typeof value !== 'string' || !value || !process.env.ENCRYPTION_KEY) {
    return value;
  }
  if (value.startsWith(ENCRYPTED_PREFIX)) return value;
  return ENCRYPTED_PREFIX + encrypt(value);
}

function decodeSecretValue(key: keyof Config, value: unknown): { value: unknown; needsMigration: boolean } {
  if (!SECRET_CONFIG_KEYS.has(key) || typeof value !== 'string' || !value) {
    return { value, needsMigration: false };
  }
  if (value.startsWith(ENCRYPTED_PREFIX)) {
    try {
      return { value: decrypt(value.slice(ENCRYPTED_PREFIX.length)), needsMigration: false };
    } catch (err) {
      logger.error(`Failed to decrypt config key ${key}:`, err);
      return { value: '', needsMigration: false };
    }
  }
  // Legacy plaintext credential stored before encryption was wired up.
  return { value, needsMigration: Boolean(process.env.ENCRYPTION_KEY) };
}

export interface Config {
  /** @deprecated Use poll_schedules table instead */
  poll_interval_hours: number;
  bluesky_enabled: boolean;
  bluesky_handle: string;
  bluesky_app_password: string;
  bluesky_top_n: number;
  youtube_enabled: boolean;
  youtube_cookies: string;
  reddit_enabled: boolean;
  reddit_cookies: string;
  reddit_top_n: number;
  discord_enabled: boolean;
  discord_token: string;
  discord_channels: string;
  discord_top_n: number;
  mastodon_enabled: boolean;
  /** Base URL of the Mastodon instance, e.g. "https://mastodon.social". */
  mastodon_instance_url: string;
  /** Personal access token (Settings → Development → Applications on the instance). */
  mastodon_access_token: string;
  mastodon_top_n: number;
  /** Whether RSS polling is on. Per-feed enable/disable lives in the
   *  `rss_feeds` table, not here. */
  rss_enabled: boolean;
  /** Run OCR over post images at poll time so their text is searchable. */
  ocr_enabled: boolean;
  feed_title: string;
  feed_ttl_days: number;
  feed_token: string;
  ui_password: string;
}

// Generate a random token for feed access
export function generateFeedToken(): string {
  return crypto.randomBytes(24).toString('base64url');
}

const DEFAULT_CONFIG: Config = {
  poll_interval_hours: 4,
  bluesky_enabled: false,
  bluesky_handle: '',
  bluesky_app_password: '',
  bluesky_top_n: 20,
  youtube_enabled: false,
  youtube_cookies: '',
  reddit_enabled: false,
  reddit_cookies: '',
  reddit_top_n: 30,
  discord_enabled: false,
  discord_token: '',
  discord_channels: '[]',
  discord_top_n: 20,
  mastodon_enabled: false,
  mastodon_instance_url: '',
  mastodon_access_token: '',
  mastodon_top_n: 20,
  rss_enabled: false,
  ocr_enabled: true,
  feed_title: 'Slowfeed',
  feed_ttl_days: 14,
  feed_token: generateFeedToken(),
  ui_password: 'changeme',
};

let cachedConfig: Config | null = null;
let cacheTimestamp = 0;
const CACHE_TTL = 60000; // Cache config for 60 seconds

export async function loadConfig(forceReload = false): Promise<Config> {
  // Return cached config if valid and not forcing reload
  if (!forceReload && cachedConfig && Date.now() - cacheTimestamp < CACHE_TTL) {
    return cachedConfig;
  }

  const { rows } = await query<{ key: string; value: unknown }>(
    'SELECT key, value FROM config'
  );

  const config: Config = { ...DEFAULT_CONFIG };
  const existingKeys = new Set<string>();
  const toEncrypt: Array<[keyof Config, string]> = [];

  for (const row of rows) {
    existingKeys.add(row.key);
    if (row.key in config) {
      const k = row.key as keyof Config;
      const decoded = decodeSecretValue(k, row.value);
      // eslint-disable-next-line @typescript-eslint/no-explicit-any
      (config as any)[k] = decoded.value;
      if (decoded.needsMigration && typeof decoded.value === 'string') {
        toEncrypt.push([k, decoded.value]);
      }
    }
  }

  // Transparently encrypt any legacy plaintext credentials at rest.
  for (const [k, plaintext] of toEncrypt) {
    try {
      const encoded = encodeSecretValue(k, plaintext);
      await query(
        `UPDATE config SET value = $2, updated_at = NOW() WHERE key = $1`,
        [k, JSON.stringify(encoded)]
      );
    } catch (err) {
      logger.warn(`Failed to migrate config key ${k} to encrypted storage:`, err);
    }
  }

  // Persist feed_token if not already in DB (so it survives restarts)
  if (!existingKeys.has('feed_token')) {
    await query(
      `INSERT INTO config (key, value, updated_at) VALUES ($1, $2, NOW())
       ON CONFLICT (key) DO NOTHING`,
      ['feed_token', JSON.stringify(config.feed_token)]
    );
  }

  cachedConfig = config;
  cacheTimestamp = Date.now();
  return config;
}

export function getConfig(): Config {
  if (!cachedConfig) {
    throw new Error('Config not loaded. Call loadConfig() first.');
  }
  return cachedConfig;
}

/**
 * Set config directly without loading from DB (for CLI/testing)
 */
export function setConfig(config: Partial<Config>): void {
  cachedConfig = { ...DEFAULT_CONFIG, ...config };
  cacheTimestamp = Date.now();
}

export async function setConfigValue<K extends keyof Config>(
  key: K,
  value: Config[K]
): Promise<void> {
  const stored = encodeSecretValue(key, value);
  await query(
    `INSERT INTO config (key, value, updated_at)
     VALUES ($1, $2, NOW())
     ON CONFLICT (key) DO UPDATE SET value = $2, updated_at = NOW()`,
    [key, JSON.stringify(stored)]
  );

  // Invalidate cache
  cachedConfig = null;
  cacheTimestamp = 0;
}

export async function setConfigValues(
  values: Partial<Config>
): Promise<void> {
  for (const [key, value] of Object.entries(values)) {
    await setConfigValue(key as keyof Config, value as Config[keyof Config]);
  }
}

export async function getConfigValue<K extends keyof Config>(
  key: K
): Promise<Config[K]> {
  const { rows } = await query<{ value: Config[K] }>(
    'SELECT value FROM config WHERE key = $1',
    [key]
  );

  if (rows.length === 0) {
    return DEFAULT_CONFIG[key];
  }

  return decodeSecretValue(key, rows[0].value).value as Config[K];
}
