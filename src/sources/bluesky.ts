import { BskyAgent, AppBskyFeedDefs, AppBskyEmbedImages, AppBskyEmbedExternal, AppBskyEmbedRecord, AppBskyEmbedRecordWithMedia, AppBskyEmbedVideo } from '@atproto/api';
import { getConfig } from '../config.js';
import { logger } from '../logger.js';
import { mergeThreadsByRoot } from '../thread-merge.js';
import type { DigestPost, PostMedia, PostLink } from '../types/index.js';

let agent: BskyAgent | null = null;
let lastLoginTime: number = 0;
let lastCredentialsKey: string = '';
const SESSION_DURATION = 60 * 60 * 1000; // 1 hour

async function getAgent(): Promise<BskyAgent> {
  const config = getConfig();

  if (!config.bluesky_handle || !config.bluesky_app_password) {
    throw new Error('Bluesky handle or app password not configured. Update them in Settings → Bluesky.');
  }

  const credentialsKey = `${config.bluesky_handle}\0${config.bluesky_app_password}`;

  // Reuse agent only if session is still valid AND credentials haven't changed
  if (agent && lastCredentialsKey === credentialsKey && Date.now() - lastLoginTime < SESSION_DURATION) {
    return agent;
  }

  try {
    const freshAgent = new BskyAgent({ service: 'https://bsky.social' });

    await freshAgent.login({
      identifier: config.bluesky_handle,
      password: config.bluesky_app_password,
    });

    agent = freshAgent;
    lastCredentialsKey = credentialsKey;
    lastLoginTime = Date.now();
    logger.info(`Bluesky logged in as ${config.bluesky_handle}`);

    return agent;
  } catch (err) {
    logger.error('Bluesky login failed:', err);
    agent = null;
    lastCredentialsKey = '';
    throw new Error(`Bluesky login failed: ${describeError(err)}`);
  }
}

// ---- Helpers ----

function getPostUrl(post: AppBskyFeedDefs.PostView): string {
  const parts = post.uri.split('/');
  const rkey = parts[parts.length - 1];
  return `https://bsky.app/profile/${post.author.handle}/post/${rkey}`;
}

function extractImagesFromEmbed(imageView: AppBskyEmbedImages.View): PostMedia[] {
  return imageView.images.map((image) => ({
    type: 'image' as const,
    url: image.fullsize || image.thumb,
    thumbnailUrl: image.thumb,
    alt: image.alt || undefined,
    ...(image.aspectRatio && image.aspectRatio.width > 0 && image.aspectRatio.height > 0
      ? { width: image.aspectRatio.width, height: image.aspectRatio.height }
      : {}),
  }));
}

/**
 * Shape of Bluesky's `app.bsky.embed.gallery#view` embed (multi-item carousels
 * introduced after `@atproto/api@0.24`). Note items use `thumbnail` (not
 * `thumb` like `app.bsky.embed.images#viewImage`).
 */
interface GalleryEmbedView {
  $type: 'app.bsky.embed.gallery#view';
  items: Array<{
    $type?: string;
    fullsize?: string;
    thumbnail?: string;
    thumb?: string;
    playlist?: string;
    alt?: string;
    aspectRatio?: { width?: number; height?: number };
  }>;
}

function asGalleryEmbedView(embed: unknown): GalleryEmbedView | null {
  if (!embed || typeof embed !== 'object') return null;
  const e = embed as { $type?: unknown; items?: unknown };
  if (e.$type === 'app.bsky.embed.gallery#view' && Array.isArray(e.items)) {
    return e as GalleryEmbedView;
  }
  return null;
}

function extractGalleryFromEmbed(galleryView: GalleryEmbedView): PostMedia[] {
  const result: PostMedia[] = [];
  for (const item of galleryView.items) {
    const dims = item.aspectRatio?.width && item.aspectRatio?.height
      && item.aspectRatio.width > 0 && item.aspectRatio.height > 0
      ? { width: item.aspectRatio.width, height: item.aspectRatio.height }
      : {};
    if (item.playlist) {
      result.push({
        type: 'video',
        url: item.playlist,
        thumbnailUrl: item.thumbnail || item.thumb || undefined,
        alt: item.alt || undefined,
        ...dims,
      });
    } else {
      const thumb = item.thumbnail || item.thumb;
      const url = item.fullsize || thumb;
      if (url) {
        result.push({
          type: 'image',
          url,
          thumbnailUrl: thumb,
          alt: item.alt || undefined,
          ...dims,
        });
      }
    }
  }
  return result;
}

/**
 * Bluesky videos come as an HLS playlist plus a poster frame. AVPlayer plays
 * the .m3u8 natively, so no `downloadUrl` is set — as with Reddit HLS, Save
 * to Photos/Files needs a real file and there is no direct MP4 exposed here.
 */
function extractVideo(videoView: AppBskyEmbedVideo.View): PostMedia {
  return {
    type: 'video' as const,
    url: videoView.playlist,
    thumbnailUrl: videoView.thumbnail || undefined,
    alt: videoView.alt || undefined,
    ...(videoView.aspectRatio && videoView.aspectRatio.width > 0 && videoView.aspectRatio.height > 0
      ? { width: videoView.aspectRatio.width, height: videoView.aspectRatio.height }
      : {}),
  };
}

function extractExternalLink(externalView: AppBskyEmbedExternal.View): PostLink {
  const ext = externalView.external;
  return {
    url: ext.uri,
    title: ext.title || undefined,
    description: ext.description || undefined,
    imageUrl: ext.thumb || undefined,
  };
}

/**
 * Extract quoted PostView from an embed (if any)
 */
function extractQuotedPostView(embed: AppBskyFeedDefs.PostView['embed']): AppBskyFeedDefs.PostView | null {
  if (!embed) return null;

  if (AppBskyEmbedRecord.isView(embed)) {
    const rec = embed.record;
    if (AppBskyEmbedRecord.isViewRecord(rec)) {
      return { uri: rec.uri, cid: rec.cid, author: rec.author, record: rec.value, embed: rec.embeds?.[0], indexedAt: rec.indexedAt };
    }
  }

  if (AppBskyEmbedRecordWithMedia.isView(embed)) {
    const rec = embed.record.record;
    if (AppBskyEmbedRecord.isViewRecord(rec)) {
      return { uri: rec.uri, cid: rec.cid, author: rec.author, record: rec.value, embed: rec.embeds?.[0], indexedAt: rec.indexedAt };
    }
  }

  return null;
}

/**
 * Extract media and links from a post's embed (NOT quote embeds — those become quotedPost)
 */
function extractMediaAndLinks(post: AppBskyFeedDefs.PostView): { media: PostMedia[]; links: PostLink[] } {
  const media: PostMedia[] = [];
  const links: PostLink[] = [];
  const embed = post.embed;
  if (!embed) return { media, links };

  if (AppBskyEmbedImages.isView(embed)) {
    media.push(...extractImagesFromEmbed(embed));
  }

  const gallery = asGalleryEmbedView(embed);
  if (gallery) {
    media.push(...extractGalleryFromEmbed(gallery));
  }

  if (AppBskyEmbedVideo.isView(embed)) {
    media.push(extractVideo(embed));
  }

  if (AppBskyEmbedExternal.isView(embed)) {
    links.push(extractExternalLink(embed));
  }

  // Record with media: extract the media part (images/gallery/video/links), quote part handled separately
  if (AppBskyEmbedRecordWithMedia.isView(embed)) {
    const mediaEmbed = embed.media;
    if (AppBskyEmbedImages.isView(mediaEmbed)) {
      media.push(...extractImagesFromEmbed(mediaEmbed));
    }
    const mediaGallery = asGalleryEmbedView(mediaEmbed);
    if (mediaGallery) {
      media.push(...extractGalleryFromEmbed(mediaGallery));
    }
    if (AppBskyEmbedVideo.isView(mediaEmbed)) {
      media.push(extractVideo(mediaEmbed));
    }
    if (AppBskyEmbedExternal.isView(mediaEmbed)) {
      links.push(extractExternalLink(mediaEmbed));
    }
  }

  return { media, links };
}

/**
 * Convert a PostView into a tree-node DigestPost.
 * Recursively handles quotedPost. Does NOT handle replies (caller does that).
 */
/** Bluesky NSFW labels — `porn`, `sexual`, `nudity`, `graphic-media`. */
const NSFW_LABEL_VALUES = new Set(['porn', 'sexual', 'nudity', 'graphic-media']);

/** True if the post (or any of its embedded media) carries an NSFW label. */
function isNSFWPost(post: AppBskyFeedDefs.PostView): boolean {
  const labels = (post.labels as Array<{ val?: string }> | undefined) ?? [];
  if (labels.some(l => l.val && NSFW_LABEL_VALUES.has(l.val))) return true;

  // Embeds (especially media-only posts) carry their own labels.
  const embed = post.embed as { images?: Array<{ alt?: string }>; record?: { labels?: Array<{ val?: string }> } } | undefined;
  const embedLabels = (embed?.record?.labels as Array<{ val?: string }> | undefined) ?? [];
  if (embedLabels.some(l => l.val && NSFW_LABEL_VALUES.has(l.val))) return true;

  return false;
}

/** Shape of the richtext link annotations on a Bluesky post record. */
interface RecordFacet {
  index?: { byteStart?: number; byteEnd?: number };
  features?: Array<{ $type?: string; uri?: string }>;
}

/**
 * Rewrite truncated display links in post text as Markdown `[text](url)`.
 *
 * Bluesky post TEXT carries only the shortened display form of a link
 * ("www.example.com/2025/05/22/t..."); the real URL lives in the record's
 * link facets. Rewriting the facet range as a Markdown span keeps the
 * pretty truncated text while giving the client the full target — its
 * linkifier renders `[text](url)` as a tappable link. Bare links whose
 * visible text IS the full URL are left alone (the client's data detector
 * already handles those). Facet offsets are UTF-8 BYTE offsets, hence the
 * Buffer arithmetic; replacements run back-to-front so earlier offsets
 * stay valid.
 */
function expandLinkFacets(text: string, facets: RecordFacet[] | undefined): string {
  if (!facets?.length) return text;
  const bytes = Buffer.from(text, 'utf8');

  const linkRanges = facets
    .map(f => ({
      start: f.index?.byteStart,
      end: f.index?.byteEnd,
      uri: f.features?.find(feat => feat.$type === 'app.bsky.richtext.facet#link')?.uri,
    }))
    .filter((r): r is { start: number; end: number; uri: string } =>
      typeof r.start === 'number' && typeof r.end === 'number' &&
      r.start >= 0 && r.end <= bytes.length && r.start < r.end &&
      typeof r.uri === 'string' && /^https?:\/\//i.test(r.uri))
    .sort((a, b) => b.start - a.start);

  let out = bytes;
  for (const range of linkRanges) {
    // Strip brackets/parens from the visible text so it can't break the
    // Markdown span syntax it's about to be embedded in.
    const visible = out.slice(range.start, range.end).toString('utf8').replace(/[\[\]()]/g, '');
    if (visible === range.uri) continue; // bare full URL — detector handles it
    const markdown = `[${visible}](${range.uri})`;
    out = Buffer.concat([
      out.slice(0, range.start),
      Buffer.from(markdown, 'utf8'),
      out.slice(range.end),
    ]);
  }
  return out.toString('utf8');
}

function postViewToNode(post: AppBskyFeedDefs.PostView, repostedBy?: string): DigestPost {
  const record = post.record as { text?: string; facets?: RecordFacet[] };
  const url = getPostUrl(post);
  const postId = post.uri.split('/').pop() || post.cid;
  const { media, links } = extractMediaAndLinks(post);
  const text = expandLinkFacets(record.text || '', record.facets);

  // Recursively convert quoted post
  const quotedView = extractQuotedPostView(post.embed);
  const quotedPost = quotedView ? postViewToNode(quotedView) : undefined;

  const displayName = post.author.displayName || undefined;
  const nsfw = isNSFWPost(post);

  return {
    postId,
    // Title uses the RAW text (truncated display links, no Markdown) —
    // it's shown in list rows / notifications where markup would leak.
    title: `@${post.author.handle}: ${record.text?.substring(0, 100) || 'Post'}`,
    content: text,
    url,
    author: `@${post.author.handle}`,
    publishedAt: new Date(post.indexedAt),
    metadata: {
      avatarUrl: post.author.avatar || undefined,
      displayName,
      repostedBy,
      ...(nsfw ? { nsfw: true } : {}),
    },
    media: media.length > 0 ? media : undefined,
    links: links.length > 0 ? links : undefined,
    quotedPost,
  };
}

/**
 * Error text that includes the SDK's validation detail.
 *
 * When Bluesky returns a response shape the bundled lexicons don't know, the
 * SDK throws XRPCInvalidResponseError with the generic message "The server
 * gave an invalid response and may be out of date" — and puts the actual
 * reason (which field, what was expected) in `cause`. Two polls failed with
 * only the generic text in the logs, which said nothing about WHAT changed.
 * Surface the cause so the next schema drift names itself.
 */
function describeError(err: unknown): string {
  if (!(err instanceof Error)) return String(err);
  const cause = (err as { cause?: unknown }).cause;
  const detail = cause instanceof Error ? cause.message : cause ? String(cause) : '';
  return detail ? `${err.message} [${detail}]` : err.message;
}

/**
 * Fetch ancestors for a post and build a nested tree from root → ... → this post.
 * Returns the root DigestPost with the timeline post as the deepest leaf in replies[].
 */
async function buildThreadTree(
  bskyAgent: BskyAgent,
  post: AppBskyFeedDefs.PostView,
  repostedBy?: string
): Promise<DigestPost> {
  const leafNode = postViewToNode(post, repostedBy);

  try {
    // parentHeight is the max ancestors to walk — use the lexicon max (1000).
    // At the old value (20), deep threads truncated at different heights for
    // different timeline posts, yielding different pseudo-roots for the SAME
    // conversation, which mergeThreadsByRoot couldn't unify → the digest
    // showed overlapping copies of the thread.
    const threadResponse = await bskyAgent.getPostThread({ uri: post.uri, depth: 0, parentHeight: 1000 });
    if (!threadResponse.success) return leafNode;

    // Collect ancestors from root to parent (not including the post itself)
    const ancestors: AppBskyFeedDefs.PostView[] = [];
    const current = threadResponse.data.thread;
    if (AppBskyFeedDefs.isThreadViewPost(current)) {
      let parent = current.parent;
      while (parent && AppBskyFeedDefs.isThreadViewPost(parent)) {
        ancestors.unshift(parent.post);
        parent = parent.parent;
      }
    }

    if (ancestors.length === 0) return leafNode;

    // Build the tree: root → ancestor1 → ancestor2 → ... → leaf
    // Start from the leaf and wrap upward
    let tree = leafNode;
    for (let i = ancestors.length - 1; i >= 0; i--) {
      const ancestorNode = postViewToNode(ancestors[i]);
      ancestorNode.replies = [tree];
      tree = ancestorNode;
    }

    return tree;
  } catch (err) {
    logger.debug(`Failed to build thread tree for ${post.uri}: ${(err as Error).message}`);
    return leafNode;
  }
}

// ---- Main poll function ----

export async function pollBluesky(): Promise<DigestPost[]> {
  const config = getConfig();

  if (!config.bluesky_enabled) {
    logger.debug('Bluesky polling disabled');
    return [];
  }

  const bskyAgent = await getAgent();

  logger.info('Polling Bluesky timeline...');

  try {
    // Transient network failures ("fetch failed" out of undici — DNS blip,
    // socket reset) were failing the whole poll and surfacing an error
    // digest. Retry the timeline fetch a couple of times before giving up.
    let timeline;
    let lastError: unknown;
    for (let attempt = 1; attempt <= 3; attempt++) {
      try {
        timeline = await bskyAgent.getTimeline({ limit: 100 });
        break;
      } catch (err) {
        lastError = err;
        logger.warn(`Bluesky timeline fetch attempt ${attempt}/3 failed: ${describeError(err)}`);
        if (attempt < 3) await new Promise(r => setTimeout(r, attempt * 2000));
      }
    }
    if (!timeline) throw lastError;

    if (!timeline.success) {
      throw new Error('Failed to fetch Bluesky timeline');
    }

    // Deduplicate posts by URI
    const seenUris = new Set<string>();
    const uniqueFeed = timeline.data.feed.filter((fp) => {
      if (seenUris.has(fp.post.uri)) return false;
      seenUris.add(fp.post.uri);
      return true;
    });

    const duplicatesRemoved = timeline.data.feed.length - uniqueFeed.length;
    if (duplicatesRemoved > 0) {
      logger.debug(`Bluesky: filtered out ${duplicatesRemoved} duplicate posts`);
    }

    const topPosts = uniqueFeed.slice(0, config.bluesky_top_n);
    const digestPosts: DigestPost[] = [];
    const addedUris = new Set<string>();

    // Cache thread fetches by root URI to avoid duplicate API calls
    const threadCache = new Map<string, DigestPost>();

    for (const feedViewPost of topPosts) {
      const post = feedViewPost.post;
      if (addedUris.has(post.uri)) continue;
      addedUris.add(post.uri);

      // Detect repost
      const reason = feedViewPost.reason as { $type?: string; by?: { handle?: string; displayName?: string } } | undefined;
      const isRepost = reason?.$type === 'app.bsky.feed.defs#reasonRepost';
      const repostedBy = isRepost ? (reason?.by?.displayName || reason?.by?.handle || undefined) : undefined;

      // Detect if this is a reply
      const record = post.record as { reply?: { root?: { uri?: string }; parent?: { uri?: string } } };
      const isReply = !!record.reply?.root?.uri;

      if (isReply) {
        // Build full thread tree: root → ... → this post
        const tree = await buildThreadTree(bskyAgent, post, repostedBy);
        digestPosts.push(tree);
      } else {
        // Standalone post or quote post — just convert directly
        const node = postViewToNode(post, repostedBy);
        digestPosts.push(node);
      }
    }

    // Merge threads that share the same root post.
    // e.g. if post A appears standalone AND as root of thread A→B, keep only A→B.
    // If multiple threads share root A (A→B and A→C), merge into A→[B,C].
    const mergedPosts = mergeThreadsByRoot(digestPosts);

    logger.info(`Bluesky poll complete: found ${mergedPosts.length} posts (${digestPosts.length} before merge)`);
    return mergedPosts;
  } catch (err) {
    logger.error('Bluesky polling failed:', err);
    throw err;
  }
}

export async function testBlueskyConnection(): Promise<{ success: boolean; error?: string }> {
  try {
    const bskyAgent = await getAgent();

    const profile = await bskyAgent.getProfile({ actor: getConfig().bluesky_handle });
    if (!profile.success) {
      return { success: false, error: 'Failed to fetch profile' };
    }

    // Exercise the call polling actually makes. getProfile can succeed while
    // getTimeline fails lexicon validation (that is exactly what happened
    // when the SDK fell behind Bluesky's schema), and a "Test" that passes
    // in that state is worse than no test.
    const timeline = await bskyAgent.getTimeline({ limit: 1 });
    if (!timeline.success) {
      return { success: false, error: 'Failed to fetch timeline' };
    }

    return { success: true };
  } catch (err) {
    return { success: false, error: describeError(err) };
  }
}
