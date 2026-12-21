import { getConfig } from '../config.js';
import { logger } from '../logger.js';
import type { DigestPost, PostMedia, PostLink } from '../types/index.js';

const USER_AGENT = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/136.0.0.0 Safari/537.36';

interface RedditPost {
  id: string;
  title: string;
  author: string;
  subreddit: string;
  url: string;
  permalink: string;
  /** HTML-formatted selftext scraped from the listing expando, or `''` for
   *  non-self posts. The poll loop uses this as a fallback when the per-post
   *  `.json` fetch fails or returns no `selftext_html`. */
  selftextHtml: string;
  score: number;
  /** `null` when old.reddit didn't expose a count on the thing; the JSON pass
   *  fills this in when available. */
  numComments: number | null;
  createdUtc: number;
  thumbnail: string | null;
  isSelf: boolean;
  isImage: boolean;
  isVideo: boolean;
  isGallery: boolean;
  previewUrl: string | null;
  /** Link-flair label scraped from the listing's `.linkflairlabel` span.
   *  Fallback for when the per-post `.json` fetch fails (no colors here). */
  flair: string | null;
}

function getRedditCookies(): string {
  try {
    const config = getConfig();
    return config.reddit_cookies || '';
  } catch {
    return '';
  }
}

async function fetchPage(url: string): Promise<string> {
  const cookies = getRedditCookies();

  // Send a full browser-like header set. Reddit's bot defenses 403 anything
  // that's missing the Sec-Fetch-* family or Upgrade-Insecure-Requests, even
  // with a real Chrome User-Agent — the User-Agent alone isn't enough
  // anymore.
  const headers: Record<string, string> = {
    'User-Agent': USER_AGENT,
    'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8',
    'Accept-Language': 'en-US,en;q=0.9',
    'Accept-Encoding': 'gzip, deflate, br',
    'Cache-Control': 'no-cache',
    'Pragma': 'no-cache',
    'Sec-Fetch-Dest': 'document',
    'Sec-Fetch-Mode': 'navigate',
    'Sec-Fetch-Site': 'none',
    'Sec-Fetch-User': '?1',
    'Upgrade-Insecure-Requests': '1',
  };

  if (cookies) {
    headers['Cookie'] = cookies;
  }

  const response = await fetch(url, { headers, signal: AbortSignal.timeout(15_000) });

  // An expired/invalid session doesn't 403 anymore — old.reddit.com 302s to
  // its login page (200, zero posts). fetch follows the redirect, so check
  // where we actually landed.
  if (/\/login\b/i.test(new URL(response.url).pathname)) {
    const hint = cookies
      ? 'Reddit cookies have expired — re-export them from your browser in Settings → Reddit.'
      : 'Reddit requires a session for this page — supply browser cookies in Settings → Reddit.';
    throw new Error(`Reddit redirected ${url} to its login page. ${hint}`);
  }

  if (!response.ok) {
    if (response.status === 403) {
      // Distinguish stale-cookies vs bot-block so the user knows what to do.
      const hint = cookies
        ? ' (Reddit cookies may have expired — re-export them from your browser in Settings → Reddit.)'
        : ' (Reddit blocks anonymous scraping — supply browser cookies in Settings → Reddit.)';
      throw new Error(`Failed to fetch ${url}: 403${hint}`);
    }
    throw new Error(`Failed to fetch ${url}: ${response.status}`);
  }

  return response.text();
}

/**
 * What old.reddit.com's header says about our session.
 *
 * A stale `reddit_session` cookie doesn't 403 and doesn't always redirect —
 * Reddit can serve the LOGGED-OUT front page (r/popular) with a 200, and the
 * poller would digest it as if it were the user's subscriptions. That is
 * exactly what "my Reddit digest isn't from my subreddits" looks like.
 *
 * Logged in, the header carries the account's /user/<name> link (and a logout
 * form); logged out, it carries the "Want to join? Log in or sign up" prompt.
 * `loggedIn` requires POSITIVE evidence of a session so a slightly-off marker
 * can't false-flag every poll as expired.
 */
export function detectRedditSession(html: string): {
  loggedIn: boolean;
  loggedOut: boolean;
  username: string | null;
} {
  const userMatch = html.match(
    /<span class="user">\s*<a[^>]*href="https?:\/\/(?:old\.|www\.)?reddit\.com\/user\/([^"\/]+)\/?"/i
  );
  const hasLogoutForm = /<form[^>]*class="[^"]*\blogout\b/i.test(html);
  const loggedIn = !!userMatch || hasLogoutForm;
  const loggedOut = /Log in or sign up|Want to join\?/i.test(html);
  return {
    loggedIn,
    loggedOut,
    username: userMatch ? decodeHtmlEntities(userMatch[1]) : null,
  };
}

function extractPosts(html: string): RedditPost[] {
  const posts: RedditPost[] = [];

  // Match each post thing div - old.reddit.com structure
  // The data attributes may be in different orders, so we need to be flexible
  const thingRegex = /<div[^>]*class="[^"]*\bthing\b[^"]*"[^>]*>/gi;
  let match;

  while ((match = thingRegex.exec(html)) !== null) {
    const startIndex = match.index;
    // Find the end of this thing's opening tag to get all attributes
    const tagEnd = html.indexOf('>', startIndex) + 1;
    const openingTag = html.substring(startIndex, tagEnd);

    // Skip if not a link post (t3)
    if (!openingTag.includes('data-fullname="t3_')) continue;

    // Extract the thing block (approximate - get enough content)
    const blockEnd = html.indexOf('<div class=" thing', startIndex + 100);
    const thingBlock = html.substring(startIndex, blockEnd > startIndex ? blockEnd : startIndex + 5000);

    // Extract data attributes from opening tag
    const idMatch = openingTag.match(/data-fullname="t3_([^"]+)"/);
    const subredditMatch = openingTag.match(/data-subreddit="([^"]+)"/);
    const authorMatch = openingTag.match(/data-author="([^"]+)"/);
    const urlMatch = openingTag.match(/data-url="([^"]+)"/);
    const permalinkMatch = openingTag.match(/data-permalink="([^"]+)"/);
    const scoreMatch = openingTag.match(/data-score="([^"]+)"/);
    const timestampMatch = openingTag.match(/data-timestamp="([^"]+)"/);
    const commentsMatch = openingTag.match(/data-comments-count="([^"]+)"/);

    if (!idMatch) continue;

    const id = idMatch[1];
    const subreddit = subredditMatch ? subredditMatch[1] : 'unknown';
    const author = authorMatch ? authorMatch[1] : 'unknown';
    const postUrl = urlMatch ? decodeHtmlEntities(urlMatch[1]) : '';
    const permalink = permalinkMatch ? permalinkMatch[1] : `/r/${subreddit}/comments/${id}`;
    const score = scoreMatch ? parseInt(scoreMatch[1], 10) || 0 : 0;
    const timestamp = timestampMatch ? parseInt(timestampMatch[1], 10) : Date.now();
    const numComments = commentsMatch ? parseInt(commentsMatch[1], 10) : null;

    // Extract title from the thing block
    const titleMatch = thingBlock.match(/<a[^>]*class="[^"]*title[^"]*"[^>]*>([^<]+)<\/a>/i) ||
                       thingBlock.match(/<p class="title"[^>]*>.*?<a[^>]*>([^<]+)<\/a>/is);
    const title = titleMatch ? decodeHtmlEntities(titleMatch[1].trim()) : 'Unknown Title';

    const isSelf = postUrl.startsWith('/r/') || postUrl.includes('reddit.com/r/');

    // Detect image URLs
    const imageExtensions = /\.(jpg|jpeg|png|gif|webp)(\?.*)?$/i;
    const imageHosts = /^https?:\/\/(i\.redd\.it|i\.imgur\.com|imgur\.com\/[a-zA-Z0-9]+\.|preview\.redd\.it|external-preview\.redd\.it)/i;
    const isImage = !isSelf && (imageExtensions.test(postUrl) || imageHosts.test(postUrl));

    // Detect video URLs
    const videoHosts = /^https?:\/\/(v\.redd\.it|gfycat\.com|redgifs\.com|streamable\.com)/i;
    const isVideo = !isSelf && videoHosts.test(postUrl);

    // Detect gallery URLs
    const isGallery = /reddit\.com\/gallery\//i.test(postUrl) || /\/gallery\//i.test(postUrl);

    // Try to extract preview URL from thing block
    let previewUrl: string | null = null;
    const previewMatch = thingBlock.match(/data-url="(https?:\/\/preview\.redd\.it\/[^"]+)"/i) ||
                         thingBlock.match(/data-url="(https?:\/\/i\.redd\.it\/[^"]+)"/i);
    if (previewMatch) {
      previewUrl = decodeHtmlEntities(previewMatch[1]);
    }

    // Extract selftext for self posts. old.reddit.com inlines the rendered
    // post body in the expando's `data-cachedhtml` attribute (double-encoded:
    // HTML-entity-escaped). We decode once to recover the real HTML; the poll
    // loop runs it through `stripHtmlToPlainText` later.
    let selftextHtml = '';
    if (isSelf) {
      const expandoMatch = thingBlock.match(/<div[^>]*class="[^"]*\bexpando\b[^"]*"[^>]*\bdata-cachedhtml="([^"]*)"/i);
      if (expandoMatch && expandoMatch[1]) {
        selftextHtml = decodeHtmlEntities(expandoMatch[1]);
      }
    }

    // Link flair from the listing (`<span class="linkflairlabel …">Label</span>`).
    // Colors aren't in the listing HTML — the JSON pass supplies those.
    let flair: string | null = null;
    const flairMatch = thingBlock.match(/<span[^>]*class="[^"]*\blinkflairlabel\b[^"]*"[^>]*>([^<]+)<\/span>/i)
      || thingBlock.match(/<span[^>]*class="[^"]*\blinkflairlabel\b[^"]*"[^>]*\btitle="([^"]+)"/i);
    if (flairMatch && flairMatch[1]) {
      flair = decodeHtmlEntities(flairMatch[1].trim()) || null;
    }

    // For imgur single images, convert to direct image URL
    let finalUrl = postUrl.startsWith('/') ? `https://reddit.com${postUrl}` : postUrl;
    if (finalUrl.match(/^https?:\/\/imgur\.com\/[a-zA-Z0-9]+$/)) {
      // Convert imgur.com/abc to i.imgur.com/abc.jpg
      finalUrl = finalUrl.replace('imgur.com/', 'i.imgur.com/') + '.jpg';
    }

    posts.push({
      id,
      title,
      author,
      subreddit,
      url: finalUrl,
      permalink: `https://reddit.com${permalink}`,
      selftextHtml,
      score,
      numComments: Number.isFinite(numComments) ? numComments : null,
      createdUtc: timestamp / 1000,
      thumbnail: null,
      isSelf,
      isImage,
      isVideo,
      isGallery,
      previewUrl,
      flair,
    });
  }

  return posts;
}

interface RedditPostJson {
  selftextHtml: string;
  galleryImageUrls: string[];
  /** Per-image captions from media_metadata, parallel to galleryImageUrls. */
  galleryCaptions: (string | null)[];
  /**
   * Preferred video URL. HLS manifest when Reddit exposes one (AVPlayer plays
   * this natively with audio), otherwise the muted `fallback_url` MP4 for
   * GIFs / legacy posts.
   */
  videoUrl: string | null;
  /** Direct MP4 (fallback_url) when videoUrl is an HLS manifest; the client
   *  uses this for save/share since HLS isn't a downloadable file. */
  videoDownloadUrl: string | null;
  videoWidth: number | null;
  videoHeight: number | null;
  previewUrl: string | null;
  previewWidth: number | null;
  previewHeight: number | null;
  /** `null` when the JSON didn't include it; otherwise an authoritative count. */
  numComments: number | null;
  /** Reddit's `over_18` flag — true when the subreddit or post is NSFW. */
  isNSFW: boolean;
  /** Link-flair label ("Discussion", "OC", …), `null` when the post has none. */
  flair: string | null;
  /** Flair background hex color ("#ff66ac") when the subreddit sets one. */
  flairBackgroundColor: string | null;
  /** "light" | "dark" — which text color the flair background expects. */
  flairTextColor: string | null;
}

async function fetchPostJson(permalink: string): Promise<RedditPostJson | null> {
  // Route the JSON fetch through old.reddit.com — www/new.reddit.com sometimes
  // 403s scrapers that lack a bearer token while old.reddit serves the same
  // `.json` endpoint without auth.
  const jsonUrl = permalink
    .replace('https://reddit.com/', 'https://old.reddit.com/')
    .replace('https://www.reddit.com/', 'https://old.reddit.com/')
    + '.json';

  try {
    const cookies = getRedditCookies();

    const headers: Record<string, string> = {
      'User-Agent': USER_AGENT,
      'Accept': 'application/json',
    };
    if (cookies) {
      headers['Cookie'] = cookies;
    }

    const response = await fetch(jsonUrl, { headers, signal: AbortSignal.timeout(15_000) });
    if (!response.ok) {
      logger.debug(`Reddit post JSON fetch failed: ${response.status} ${jsonUrl}`);
      return null;
    }

    const json = await response.json() as Array<{
      data: {
        children: Array<{
          data: {
            selftext_html?: string;
            selftext?: string;
            thumbnail?: string;
            num_comments?: number;
            over_18?: boolean;
            link_flair_text?: string | null;
            link_flair_background_color?: string | null;
            link_flair_text_color?: string | null;
            preview?: {
              images?: Array<{
                source?: { url?: string; width?: number; height?: number };
                resolutions?: Array<{ url?: string; width?: number; height?: number }>;
              }>;
            };
            media_metadata?: Record<string, {
              status: string;
              s?: { u?: string; gif?: string };
              caption?: string;
            }>;
            gallery_data?: { items: Array<{ media_id: string }> };
            media?: {
              reddit_video?: {
                fallback_url?: string;
                hls_url?: string;
                dash_url?: string;
                is_gif?: boolean;
                width?: number;
                height?: number;
              };
            };
            secure_media?: {
              reddit_video?: {
                fallback_url?: string;
                hls_url?: string;
                dash_url?: string;
                is_gif?: boolean;
                width?: number;
                height?: number;
              };
            };
            crosspost_parent_list?: Array<{
              media?: {
                reddit_video?: {
                  fallback_url?: string;
                  hls_url?: string;
                  dash_url?: string;
                  is_gif?: boolean;
                  width?: number;
                  height?: number;
                };
              };
              secure_media?: {
                reddit_video?: {
                  fallback_url?: string;
                  hls_url?: string;
                  dash_url?: string;
                  is_gif?: boolean;
                  width?: number;
                  height?: number;
                };
              };
              preview?: {
                images?: Array<{
                  source?: { url?: string; width?: number; height?: number };
                }>;
              };
              media_metadata?: Record<string, {
                status: string;
                s?: { u?: string; gif?: string };
                caption?: string;
              }>;
              gallery_data?: { items: Array<{ media_id: string }> };
            }>;
          };
        }>;
      };
    }>;

    if (!Array.isArray(json) || json.length === 0) return null;

    const postData = json[0]?.data?.children?.[0]?.data;
    if (!postData) return null;

    // Check crosspost parent for media
    const crosspost = postData.crosspost_parent_list?.[0];

    // Extract selftext HTML
    const selftextHtml = postData.selftext_html
      ? decodeHtmlEntities(postData.selftext_html)
      : '';

    // Extract gallery images + per-image captions (Reddit stores these in
    // media_metadata[id].caption — previously dropped on the floor).
    const galleryImageUrls: string[] = [];
    const galleryCaptions: (string | null)[] = [];
    const mediaMetadata = postData.media_metadata || crosspost?.media_metadata;
    const galleryData = postData.gallery_data || crosspost?.gallery_data;

    const pushGallery = (url: string, caption: string | undefined) => {
      galleryImageUrls.push(url.replace(/&amp;/g, '&'));
      const c = caption?.trim();
      galleryCaptions.push(c && c.length > 0 ? c : null);
    };

    if (mediaMetadata && galleryData) {
      // Use gallery_data.items for ordering
      for (const item of galleryData.items) {
        const meta = mediaMetadata[item.media_id];
        if (meta?.status === 'valid' && meta.s) {
          const url = meta.s.gif || meta.s.u;
          if (url) pushGallery(url, meta.caption);
        }
      }
    } else if (mediaMetadata) {
      // No gallery_data ordering, just iterate
      for (const meta of Object.values(mediaMetadata)) {
        if (meta?.status === 'valid' && meta.s) {
          const url = meta.s.gif || meta.s.u;
          if (url) pushGallery(url, meta.caption);
        }
      }
    }

    // Video URL. Reddit exposes three variants: `hls_url` (HLS manifest,
    // pre-muxed audio + video — AVPlayer plays it natively), `dash_url` (DASH,
    // unsupported on Apple platforms), and `fallback_url` (video-only MP4
    // with audio as a separate file). Prefer HLS; only fall back to the muted
    // MP4 for GIFs, which have no audio anyway.
    let videoUrl: string | null = null;
    let videoDownloadUrl: string | null = null;
    const redditVideo = postData.media?.reddit_video
      || postData.secure_media?.reddit_video
      || crosspost?.media?.reddit_video
      || crosspost?.secure_media?.reddit_video;

    if (redditVideo?.hls_url) {
      videoUrl = redditVideo.hls_url.replace(/&amp;/g, '&');
      // HLS can't be saved as a file — carry the direct MP4 too so the
      // client's Save to Photos / Files has downloadable bytes (video-only;
      // the client muxes in the audio track).
      videoDownloadUrl = redditVideo.fallback_url?.replace(/&amp;/g, '&') || null;
    } else if (redditVideo?.fallback_url) {
      videoUrl = redditVideo.fallback_url.replace(/&amp;/g, '&');
    }

    const videoWidth = typeof redditVideo?.width === 'number' && redditVideo.width > 0 ? redditVideo.width : null;
    const videoHeight = typeof redditVideo?.height === 'number' && redditVideo.height > 0 ? redditVideo.height : null;

    // Extract preview URL + dimensions (for images, videos, and link cards)
    let previewUrl: string | null = null;
    let previewWidth: number | null = null;
    let previewHeight: number | null = null;
    const previewImages = postData.preview?.images || crosspost?.preview?.images;
    if (previewImages && previewImages.length > 0) {
      const source = previewImages[0]?.source;
      if (source?.url) {
        previewUrl = source.url.replace(/&amp;/g, '&');
      }
      if (typeof source?.width === 'number' && source.width > 0 && typeof source?.height === 'number' && source.height > 0) {
        previewWidth = source.width;
        previewHeight = source.height;
      }
    }

    const numComments = typeof postData.num_comments === 'number' ? postData.num_comments : null;
    const isNSFW = postData.over_18 === true;

    // Link flair — the label shown next to the title on Reddit ("Discussion",
    // "OC", …). Colors come along when the subreddit sets them.
    const flair = postData.link_flair_text?.trim() || null;
    const flairBackgroundColor = postData.link_flair_background_color?.trim() || null;
    const flairTextColor = postData.link_flair_text_color?.trim() || null;

    return {
      selftextHtml, galleryImageUrls, galleryCaptions, videoUrl, videoDownloadUrl,
      videoWidth, videoHeight, previewUrl, previewWidth, previewHeight,
      numComments, isNSFW, flair, flairBackgroundColor, flairTextColor,
    };
  } catch (err) {
    logger.debug(`Failed to fetch post JSON from ${jsonUrl}: ${(err as Error).message}`);
    return null;
  }
}

function decodeHtmlEntities(text: string): string {
  return text
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'")
    .replace(/&nbsp;/g, ' ')
    .replace(/&#x27;/g, "'")
    .replace(/&#x2F;/g, '/')
    .replace(/&mdash;/g, '—')
    .replace(/&ndash;/g, '–')
    .replace(/&amp;/g, '&');
}

function stripHtmlToPlainText(html: string): string {
  return html
    .replace(/<br\s*\/?>/gi, '\n')
    .replace(/<\/p>/gi, '\n\n')
    .replace(/<\/li>/gi, '\n')
    .replace(/<li[^>]*>/gi, '- ')
    .replace(/<[^>]+>/g, '')
    .replace(/\n{3,}/g, '\n\n')
    .trim();
}

/**
 * Pull inline images out of a self-post's rendered selftext HTML. Reddit
 * inlines images as `<img>` or `<a href=".../image.jpg">` — we stripHtml
 * later, so images would otherwise vanish from the post body.
 */
function extractImagesFromSelftext(html: string): PostMedia[] {
  const found: PostMedia[] = [];
  const seen = new Set<string>();

  const imgRe = /<img\b[^>]*\bsrc=(?:"([^"]+)"|'([^']+)')[^>]*>/gi;
  for (const m of html.matchAll(imgRe)) {
    const src = (m[1] ?? m[2])?.replace(/&amp;/g, '&');
    if (src && !seen.has(src)) {
      seen.add(src);
      found.push({ type: 'image', url: src });
    }
  }

  // Reddit also commonly produces `<a href="https://i.redd.it/xxx.jpg">...</a>`
  // with no <img>. Pick those up too.
  const aRe = /<a\b[^>]*\bhref=(?:"([^"]+)"|'([^']+)')[^>]*>/gi;
  for (const m of html.matchAll(aRe)) {
    const href = (m[1] ?? m[2])?.replace(/&amp;/g, '&');
    if (!href) continue;
    if (!/\.(?:png|jpe?g|gif|webp)(?:\?|$)/i.test(href)) continue;
    if (!seen.has(href)) {
      seen.add(href);
      found.push({ type: 'image', url: href });
    }
  }

  return found;
}

export async function pollReddit(): Promise<DigestPost[]> {
  const config = getConfig();

  if (!config.reddit_enabled) {
    logger.debug('Reddit polling disabled');
    return [];
  }

  const cookies = getRedditCookies();
  const isLoggedIn = cookies.length > 0;

  logger.info(`Polling Reddit (${isLoggedIn ? 'logged in' : 'anonymous'})...`);

  try {
    // Fetch homepage - if logged in with cookies, this will be personalized
    const html = await fetchPage('https://old.reddit.com/');

    const posts = extractPosts(html);
    const session = detectRedditSession(html);

    // Say what we actually got. This one line would have made "the digest
    // isn't from my subreddits" diagnosable from the logs alone.
    const subCounts = new Map<string, number>();
    for (const p of posts) subCounts.set(p.subreddit, (subCounts.get(p.subreddit) ?? 0) + 1);
    const topSubs = Array.from(subCounts.entries())
      .sort((a, b) => b[1] - a[1])
      .slice(0, 8)
      .map(([sub, n]) => `r/${sub}×${n}`)
      .join(', ');
    logger.info(
      `Reddit session: ${session.username ? `logged in as u/${session.username}` : 'no account detected'}; ` +
      `${posts.length} posts` + (topSubs ? ` (${topSubs})` : '')
    );

    if (isLoggedIn && posts.length === 0) {
      // With cookies configured, an empty front page is a broken session
      // (or a markup change) — surface it, don't quietly emit nothing.
      throw new Error(
        'Reddit returned no posts. Cookies may have expired — re-export them from your browser in Settings → Reddit. ' +
        '(If they are fresh, old.reddit.com\'s markup may have changed.)'
      );
    }

    if (isLoggedIn && !session.loggedIn && session.loggedOut) {
      // Cookies are configured but Reddit served the logged-out front page.
      // Digesting r/popular as if it were the user's subscriptions is worse
      // than no digest: it hides the problem AND burns those posts in
      // seen_posts. Fail loudly instead.
      throw new Error(
        'Reddit cookies were not accepted: old.reddit.com served the logged-out front page instead of your subscriptions. ' +
        'Re-export cookies from your browser in Settings → Reddit.'
      );
    }

    if (posts.length === 0) {
      logger.warn('No posts found - check if cookies are valid or if old.reddit.com structure changed');
    }

    // Filter out ads (posts from u_* subreddits are promoted/sponsored content)
    const filteredPosts = posts.filter(post => !post.subreddit.startsWith('u_'));
    const adsFiltered = posts.length - filteredPosts.length;
    logger.info(`Found ${posts.length} posts on Reddit (filtered ${adsFiltered} ads)`);

    // Take top N posts
    const topPosts = filteredPosts.slice(0, config.reddit_top_n);

    const digestPosts: DigestPost[] = [];

    for (const post of topPosts) {
      const media: PostMedia[] = [];
      const links: PostLink[] = [];
      let content = '';

      // Fetch JSON data for rich content (galleries, videos, selftext)
      const postJson = await fetchPostJson(post.permalink);

      // Gallery posts: each image becomes a media entry. Only set `alt`
      // when Reddit actually has a per-image caption — the post title /
      // "title (N/M)" fallback we used to emit wasn't real alt text, so the
      // client's ALT badge was lighting up on every Reddit image.
      if (post.isGallery && postJson && postJson.galleryImageUrls.length > 0) {
        for (let i = 0; i < postJson.galleryImageUrls.length; i++) {
          const caption = postJson.galleryCaptions[i];
          media.push({
            type: 'image',
            url: postJson.galleryImageUrls[i],
            ...(caption ? { alt: caption } : {}),
          });
        }
      } else if (post.isImage) {
        // Single image post — Reddit doesn't expose alt text for these, so
        // leave the field empty. Carry preview dimensions when available so
        // the client reserves the exact aspect ratio before the image loads.
        media.push({
          type: 'image',
          url: post.url,
          ...(postJson?.previewWidth && postJson?.previewHeight
            ? { width: postJson.previewWidth, height: postJson.previewHeight }
            : {}),
        });
      }

      // Video posts — the URL is an HLS manifest when Reddit exposes one,
      // otherwise the muted fallback MP4 (GIFs). AVPlayer plays both natively;
      // no separate audio track handling needed.
      if (post.isVideo) {
        const videoUrl = postJson?.videoUrl;
        const videoPreview = postJson?.previewUrl || post.previewUrl;
        const vidW = postJson?.videoWidth ?? postJson?.previewWidth ?? null;
        const vidH = postJson?.videoHeight ?? postJson?.previewHeight ?? null;

        if (videoUrl) {
          media.push({
            type: 'video',
            url: videoUrl,
            thumbnailUrl: videoPreview || undefined,
            ...(vidW && vidH ? { width: vidW, height: vidH } : {}),
            // Present when `url` is HLS: the direct (video-only) MP4 the
            // client downloads for Save/Share, muxing in the audio.
            ...(postJson?.videoDownloadUrl ? { downloadUrl: postJson.videoDownloadUrl } : {}),
          });
        }
      }

      // Selftext: extract embedded images first (before we strip HTML) so that
      // a self/text post with inline images surfaces both text AND media.
      //
      // Source preference: the per-post `.json` response when it came back,
      // else the `data-cachedhtml` attribute we scraped from the listing. The
      // fallback is important for self posts when Reddit 403s our JSON
      // requests — without it, text posts arrive with title-only.
      const selftextHtmlRaw = postJson?.selftextHtml || post.selftextHtml;
      if (selftextHtmlRaw) {
        // Both `postJson.selftextHtml` and `post.selftextHtml` were already
        // unescaped once from Reddit's double-encoded HTML attributes; don't
        // decode entities a second time BEFORE stripping HTML tags (otherwise
        // `&lt;String&gt;` becomes `<String>` and gets stripped as a tag).
        const inlineImages = extractImagesFromSelftext(selftextHtmlRaw);
        const existingUrls = new Set(media.map(m => m.url));
        for (const img of inlineImages) {
          if (!existingUrls.has(img.url)) {
            media.push(img);
            existingUrls.add(img.url);
          }
        }

        // Full selftext — no server-side truncation. The client collapses
        // long posts behind a "Show more" expander, so cutting the text
        // here just made the full content unreachable without opening
        // Reddit.
        content = decodeHtmlEntities(stripHtmlToPlainText(selftextHtmlRaw));
      }

      // Small delay to avoid rate limiting on JSON fetch
      await new Promise(resolve => setTimeout(resolve, 300));

      // Non-self link posts: add to links array
      if (!post.isSelf && !post.isImage && !post.isVideo && !post.isGallery && post.url) {
        const previewImageUrl = postJson?.previewUrl || post.previewUrl;
        links.push({
          url: post.url,
          title: post.title,
          imageUrl: previewImageUrl || undefined,
        });
      }

      // Comment count: prefer the authoritative `.json` value when present,
      // fall back to the HTML `data-comments-count` attribute, else omit.
      const commentCount = postJson?.numComments ?? post.numComments ?? undefined;

      digestPosts.push({
        postId: post.id,
        title: post.title,
        content,
        url: post.permalink,
        author: `u/${post.author}`,
        publishedAt: new Date(post.createdUtc * 1000),
        rawJson: post,
        metadata: {
          score: post.score,
          subreddit: post.subreddit,
          ...(typeof commentCount === 'number' ? { numComments: commentCount } : {}),
          ...(postJson?.isNSFW ? { nsfw: true } : {}),
          // Flair: JSON is authoritative (label + colors); the listing
          // scrape supplies the label alone when JSON was unavailable.
          ...((postJson?.flair || post.flair) ? { flair: postJson?.flair || post.flair || undefined } : {}),
          ...(postJson?.flairBackgroundColor ? { flairBackgroundColor: postJson.flairBackgroundColor } : {}),
          ...(postJson?.flairTextColor ? { flairTextColor: postJson.flairTextColor } : {}),
        },
        ...(media.length > 0 ? { media } : {}),
        ...(links.length > 0 ? { links } : {}),
      });
    }

    logger.info(`Reddit poll complete: found ${digestPosts.length} posts`);
    return digestPosts;
  } catch (err) {
    logger.error('Reddit polling failed:', err);
    throw err;
  }
}
