import cron from 'node-cron';
import { getConfig, loadConfig } from './config.js';
import { query } from './db.js';
import { pruneOldItems } from './dedup.js';
import { pruneOldOCR } from './ocr.js';
import { logger } from './logger.js';
import { pollReddit } from './sources/reddit.js';
import { pollBluesky } from './sources/bluesky.js';
import { pollYouTube } from './sources/youtube.js';
import { pollDiscord } from './sources/discord.js';
import { pollMastodon } from './sources/mastodon.js';
import { pollRSS } from './sources/rss.js';
import { getEnabledSchedules, scheduleToCron } from './schedules.js';
import { filterNewPosts, createDigest, createErrorDigest, pruneOldDigests } from './digest.js';
import { cleanupExpiredChallenges } from './webauthn.js';
import type { PollSchedule, PollRun, SourceType, DigestPost } from './types/index.js';

// Map of schedule ID to cron job
const scheduleJobs: Map<number, cron.ScheduledTask> = new Map();
let pruneJob: cron.ScheduledTask | null = null;

// Lock to prevent concurrent poll runs
let pollRunLock = false;
let pendingPollSchedule: PollSchedule | null = null;

// Track poll status for the UI
interface PollStatus {
  source: string;
  lastPoll: Date | null;
  lastError: string | null;
  isPolling: boolean;
}

// Track schedule status
interface ScheduleStatus {
  scheduleId: number;
  scheduleName: string;
  lastRun: Date | null;
  nextRun: Date | null;
  isRunning: boolean;
}

const pollStatus: Map<string, PollStatus> = new Map([
  ['reddit', { source: 'reddit', lastPoll: null, lastError: null, isPolling: false }],
  ['bluesky', { source: 'bluesky', lastPoll: null, lastError: null, isPolling: false }],
  ['youtube', { source: 'youtube', lastPoll: null, lastError: null, isPolling: false }],
  ['discord', { source: 'discord', lastPoll: null, lastError: null, isPolling: false }],
  ['mastodon', { source: 'mastodon', lastPoll: null, lastError: null, isPolling: false }],
  ['rss', { source: 'rss', lastPoll: null, lastError: null, isPolling: false }],
]);

const scheduleStatus: Map<number, ScheduleStatus> = new Map();

// Create a new poll run record
async function createPollRun(schedule: PollSchedule): Promise<PollRun> {
  const { rows } = await query<{ id: number }>(
    `INSERT INTO poll_runs (schedule_id, schedule_name, sources, started_at, status)
     VALUES ($1, $2, $3, NOW(), 'running')
     RETURNING id`,
    [schedule.id > 0 ? schedule.id : null, schedule.name, schedule.sources]
  );

  return {
    id: rows[0].id,
    schedule_id: schedule.id > 0 ? schedule.id : null,
    schedule_name: schedule.name,
    sources: schedule.sources,
    started_at: new Date(),
    completed_at: null,
    status: 'running',
  };
}

// Mark a poll run as completed or failed
async function completePollRun(runId: number, status: 'completed' | 'failed'): Promise<void> {
  await query(
    `UPDATE poll_runs SET completed_at = NOW(), status = $1 WHERE id = $2`,
    [status, runId]
  );
}

export function getPollStatus(): Map<string, PollStatus> {
  return pollStatus;
}

export function getScheduleStatus(): Map<number, ScheduleStatus> {
  return scheduleStatus;
}

// Get poll function for a source type
function getSourcePollFn(source: SourceType): () => Promise<DigestPost[]> {
  switch (source) {
    case 'reddit':
      return pollReddit;
    case 'bluesky':
      return pollBluesky;
    case 'youtube':
      return pollYouTube;
    case 'discord':
      return pollDiscord;
    case 'mastodon':
      return pollMastodon;
    case 'rss':
      return pollRSS;
    case 'link':
      return async () => [];
  }
}

// Run a scheduled poll for specific sources
async function runScheduledPoll(schedule: PollSchedule): Promise<PollRun | null> {
  // If a poll is already running, queue one pending schedule rather than dropping it.
  if (pollRunLock) {
    logger.info(`Queueing poll "${schedule.name}" - another poll is already running`);
    pendingPollSchedule = schedule;
    return null;
  }

  // Acquire lock
  pollRunLock = true;

  const status = scheduleStatus.get(schedule.id);
  if (status) {
    status.isRunning = true;
  }

  logger.info(`Running scheduled poll "${schedule.name}" for sources: ${schedule.sources.join(', ')}`);

  let pollRun: PollRun | null = null;
  let hasError = false;
  let hasContent = false;

  try {
    // Create a poll run record inside try/finally so a DB error can't stick pollRunLock.
    pollRun = await createPollRun(schedule);
    logger.info(`Created poll run #${pollRun.id}`);

    // Poll each source in the schedule
    for (const source of schedule.sources) {
      const sourceStatus = pollStatus.get(source);
      if (sourceStatus) {
        sourceStatus.isPolling = true;
      }

      try {
        // Get content posts
        const pollFn = getSourcePollFn(source);
        const posts = await pollFn();

        // Filter to only new posts
        const newPosts = await filterNewPosts(posts, source);

        // Create digest if there are new posts
        if (newPosts.length > 0) {
          await createDigest(source, newPosts, schedule.id > 0 ? schedule.id : undefined, pollRun.id);
          logger.info(`Created ${source} digest with ${newPosts.length} items`);
          hasContent = true;
        } else {
          logger.info(`No new posts for ${source}`);
        }

        if (sourceStatus) {
          sourceStatus.lastPoll = new Date();
          sourceStatus.lastError = null;
        }
      } catch (err) {
        const errorMessage = err instanceof Error ? err.message : String(err);
        const stack = err instanceof Error ? err.stack : undefined;
        if (sourceStatus) {
          sourceStatus.lastError = errorMessage;
        }
        logger.error(`${source} poll failed: ${errorMessage}`);
        if (stack) logger.error(`${source} poll stack trace: ${stack}`);
        // Surface the failure in the user's feed as a one-post error digest
        // so they can read what went wrong without digging through logs.
        try {
          await createErrorDigest(source, errorMessage, schedule.id > 0 ? schedule.id : undefined, pollRun.id);
          hasContent = true;
        } catch (digestErr) {
          logger.error(`Failed to record error digest for ${source}: ${(digestErr as Error).message}`);
        }
        hasError = true;
      } finally {
        if (sourceStatus) {
          sourceStatus.isPolling = false;
        }
      }
    }

    if (status) {
      status.lastRun = new Date();
    }

    // Mark poll run as completed (or failed if there were errors)
    await completePollRun(pollRun.id, hasError ? 'failed' : 'completed');
    logger.info(`Scheduled poll "${schedule.name}" completed (run #${pollRun.id})`);

    return hasContent ? pollRun : null;
  } catch (err) {
    if (pollRun) {
      await completePollRun(pollRun.id, 'failed').catch(() => {});
    }
    throw err;
  } finally {
    if (status) {
      status.isRunning = false;
    }
    // Release lock and drain any queued schedule
    pollRunLock = false;
    const next = pendingPollSchedule;
    pendingPollSchedule = null;
    if (next) {
      void runScheduledPoll(next).catch(err => {
        logger.error(`Queued poll "${next.name}" failed:`, err);
      });
    }
  }
}

// Run prune jobs
async function runPrune(): Promise<void> {
  const config = getConfig();
  await pruneOldItems(config.feed_ttl_days);
  await pruneOldDigests(config.feed_ttl_days);
  // Drop stale OCR cache rows. Kept longer than the digests themselves so a
  // re-poll of a still-live image doesn't have to redo the recognition.
  await pruneOldOCR(config.feed_ttl_days * 2);
  await query(`DELETE FROM sessions WHERE expires_at < NOW()`);
  await cleanupExpiredChallenges();
}

export async function startScheduler(options: { runInitialPoll?: boolean } = {}): Promise<void> {
  // Stop any existing jobs first
  stopScheduler();

  // On process boot (when no poll can be running in-memory), close any orphaned
  // `running` poll_runs left behind by a previous crash or deploy restart.
  if (options.runInitialPoll && !pollRunLock) {
    try {
      const stale = await query(
        `UPDATE poll_runs SET status = 'failed', completed_at = NOW() WHERE status = 'running'`
      );
      if ((stale.rowCount ?? 0) > 0) {
        logger.warn(`Marked ${stale.rowCount} orphaned poll run(s) as failed on startup`);
      }
    } catch (err) {
      logger.warn('Failed to clean up orphaned poll runs on startup:', err);
    }
  }

  // Load enabled schedules from database
  const schedules = await getEnabledSchedules();

  if (schedules.length === 0) {
    logger.info('No schedules configured - polling will not run automatically');
    logger.info('Create a schedule in the UI to enable automatic polling');
  }

  // Create a cron job for each schedule
  for (const schedule of schedules) {
    const cronExpr = scheduleToCron(schedule);

    // Create the cron job with timezone support; isolate bad rows so one
    // invalid timezone can't brick all other schedules or crash boot.
    let job: cron.ScheduledTask;
    try {
      job = cron.schedule(
        cronExpr,
        () => {
          void runScheduledPoll(schedule).catch(err => {
            logger.error(`Scheduled poll "${schedule.name}" threw:`, err);
          });
        },
        {
          timezone: schedule.timezone,
        }
      );
    } catch (err) {
      logger.error(`Skipping schedule "${schedule.name}" (id ${schedule.id}) — invalid cron/timezone (${cronExpr}, ${schedule.timezone}):`, err);
      continue;
    }

    // Create schedule status entry
    scheduleStatus.set(schedule.id, {
      scheduleId: schedule.id,
      scheduleName: schedule.name,
      lastRun: null,
      nextRun: null, // Will be calculated on demand
      isRunning: false,
    });

    scheduleJobs.set(schedule.id, job);
    logger.info(`Schedule "${schedule.name}" registered: ${cronExpr} (${schedule.timezone})`);
  }

  // Prune old items: daily at 3 AM
  pruneJob = cron.schedule('0 3 * * *', () => {
    void runPrune().catch(err => {
      logger.error('Prune job failed:', err);
    });
  });
  logger.info('Prune job scheduled: daily at 3 AM');

  // Run initial poll ONLY on process boot (not on settings/schedule saves),
  // and fire-and-forget so startup never blocks or crashes the HTTP server.
  if (options.runInitialPoll && schedules.length > 0 && !process.env.SKIP_INITIAL_POLL) {
    logger.info('Running initial poll on startup...');
    const allSources = new Set<SourceType>();
    for (const schedule of schedules) {
      for (const source of schedule.sources) {
        allSources.add(source);
      }
    }
    const dummySchedule: PollSchedule = {
      id: 0,
      name: 'Initial Poll',
      days_of_week: [],
      time_of_day: '00:00',
      timezone: 'UTC',
      sources: Array.from(allSources),
      enabled: true,
      created_at: new Date(),
      updated_at: new Date(),
    };
    void runScheduledPoll(dummySchedule).catch(err => {
      logger.error('Initial poll failed:', err);
    });
  } else if (options.runInitialPoll && process.env.SKIP_INITIAL_POLL) {
    logger.info('Skipping initial poll (SKIP_INITIAL_POLL is set)');
  }
}

export function stopScheduler(): void {
  // Stop all schedule jobs
  for (const [id, job] of scheduleJobs) {
    job.stop();
    scheduleStatus.delete(id);
  }
  scheduleJobs.clear();

  // Stop prune job
  if (pruneJob) {
    pruneJob.stop();
    pruneJob = null;
  }

  logger.info('Scheduler stopped');
}

export async function restartScheduler(): Promise<void> {
  stopScheduler();
  await loadConfig(true);
  await startScheduler({ runInitialPoll: false });
}

// Manual trigger: run a specific schedule
export async function triggerSchedulePoll(scheduleId: number): Promise<void> {
  const schedules = await getEnabledSchedules();
  const schedule = schedules.find(s => s.id === scheduleId);

  if (!schedule) {
    throw new Error(`Schedule ${scheduleId} not found`);
  }

  logger.info(`Manual poll triggered for schedule: ${schedule.name}`);
  await runScheduledPoll(schedule);
}

// Manual trigger: poll a single source (creates a digest)
export async function triggerSourcePoll(source: SourceType, pollRunId?: number): Promise<void> {
  logger.info(`Manual poll triggered for: ${source}`);

  const sourceStatus = pollStatus.get(source);
  if (sourceStatus) {
    sourceStatus.isPolling = true;
  }

  try {
    // Get content posts
    const pollFn = getSourcePollFn(source);
    const posts = await pollFn();

    // Filter to only new posts
    const newPosts = await filterNewPosts(posts, source);

    // Create digest if there are new posts
    if (newPosts.length > 0) {
      await createDigest(source, newPosts, undefined, pollRunId);
      logger.info(`Created ${source} digest with ${newPosts.length} items`);
    } else {
      logger.info(`No new posts for ${source}`);
    }

    if (sourceStatus) {
      sourceStatus.lastPoll = new Date();
      sourceStatus.lastError = null;
    }
  } catch (err) {
    const errorMessage = err instanceof Error ? err.message : String(err);
    const stack = err instanceof Error ? err.stack : undefined;
    if (sourceStatus) {
      sourceStatus.lastError = errorMessage;
    }
    logger.error(`${source} poll failed: ${errorMessage}`);
    if (stack) logger.error(`${source} poll stack trace: ${stack}`);
    throw err;
  } finally {
    if (sourceStatus) {
      sourceStatus.isPolling = false;
    }
  }
}

// Test/dry-run: poll a source and return posts without persisting anything
export async function triggerTestPoll(source: SourceType): Promise<DigestPost[]> {
  logger.info(`Test poll triggered for: ${source}`);

  const pollFn = getSourcePollFn(source);
  const posts = await pollFn();

  logger.info(`Test poll for ${source}: ${posts.length} posts fetched (not persisted)`);
  return posts;
}

// Manual trigger: poll all enabled sources
export async function triggerMainPoll(): Promise<PollRun | null> {
  logger.info('Manual poll triggered for all sources');

  const config = getConfig();
  const sources: SourceType[] = [];

  if (config.reddit_enabled) sources.push('reddit');
  if (config.bluesky_enabled) sources.push('bluesky');
  if (config.youtube_enabled) sources.push('youtube');
  if (config.discord_enabled) sources.push('discord');
  if (config.mastodon_enabled) sources.push('mastodon');
  if (config.rss_enabled) sources.push('rss');

  if (sources.length === 0) {
    logger.info('No sources enabled');
    return null;
  }

  // Create a manual poll run
  const manualSchedule: PollSchedule = {
    id: 0,
    name: 'Manual Poll',
    days_of_week: [],
    time_of_day: '00:00',
    timezone: 'UTC',
    sources,
    enabled: true,
    created_at: new Date(),
    updated_at: new Date(),
  };

  // Route through runScheduledPoll so manual polls respect pollRunLock and
  // create error digests consistently.
  return runScheduledPoll(manualSchedule);
}
