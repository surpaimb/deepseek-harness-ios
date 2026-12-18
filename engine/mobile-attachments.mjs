import { AsyncLocalStorage } from 'node:async_hooks';
import { createHash, randomUUID } from 'node:crypto';
import { constants } from 'node:fs';
import { link, lstat, mkdir, open, realpath, unlink, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { AttachmentError, AttachmentStore } from '@deepseek-ai/dsh-attachment';
import jpeg from 'jpeg-js';
import { PNG } from 'pngjs';

const png = 'image/png';
const jpg = 'image/jpeg';
const imageIdPattern = /^[0-9a-f]{64}$/;
const signature = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);
const digest = data => createHash('sha256').update(data).digest('hex');
const workspaceImageRead = new AsyncLocalStorage();

// The upstream read_image tool calls saveImage without passing its execution signal.
export function withWorkspaceImageReadSignal(signal, run) {
  return workspaceImageRead.run(signal, run);
}

export const mobileImageLimits = Object.freeze({
  maxImageBytes: 2 * 1024 * 1024,
  maxImagesPerMessage: 4,
  maxMessageImageBytes: 6 * 1024 * 1024,
  maxImagePixels: 4_194_304,
  maxImageDimension: 2048,
  mediaTypes: Object.freeze([png, jpg]),
});

function checkDimensions(width, height) {
  if (!Number.isInteger(width) || !Number.isInteger(height) || width < 1 || height < 1) {
    throw new AttachmentError('Invalid image dimensions', 'INVALID_IMAGE');
  }
  if (Math.max(width, height) > mobileImageLimits.maxImageDimension) {
    throw new AttachmentError('Image exceeds the maximum edge length', 'IMAGE_DIMENSION_TOO_LARGE');
  }
  if (width * height > mobileImageLimits.maxImagePixels) {
    throw new AttachmentError('Image exceeds the maximum pixel count', 'IMAGE_TOO_MANY_PIXELS');
  }
}

// Check every PNG chunk before handing it to the decoder. The non-interlaced
// decoder bounds inflation to the raster length computed from IHDR.
function pngDimensions(data, normalized = false) {
  if (data.length < 45 || data.readUInt32BE(8) !== 13 ||
      data.toString('ascii', 12, 16) !== 'IHDR' || data[28] !== 0) {
    throw new AttachmentError('Expected a non-interlaced PNG image', 'INVALID_IMAGE');
  }
  const dimensions = [data.readUInt32BE(16), data.readUInt32BE(20)];
  checkDimensions(...dimensions);
  for (let offset = 8; offset + 12 <= data.length;) {
    const length = data.readUInt32BE(offset);
    const type = data.toString('ascii', offset + 4, offset + 8);
    const next = offset + length + 12;
    if (next > data.length || (type === 'IHDR' && offset !== 8) || type === 'acTL' ||
        (normalized && !['IHDR', 'IDAT', 'IEND'].includes(type))) break;
    if (type === 'IEND' && length === 0 && next === data.length) return dimensions;
    offset = next;
  }
  throw new AttachmentError('Invalid or animated PNG image', 'INVALID_IMAGE');
}

function jpegDimensions(data) {
  // SOF0, SOF1 and SOF2 are the frame types supported by the decoder.
  for (let offset = 2; offset < data.length - 8;) {
    if (data[offset++] !== 0xff) break;
    while (data[offset] === 0xff) offset++;
    const marker = data[offset++];
    if (marker === 0xd9 || marker === 0xda || offset + 8 > data.length) break;
    const length = data.readUInt16BE(offset);
    if (length < 2 || offset + length > data.length) break;
    if ([0xc0, 0xc1, 0xc2].includes(marker)) {
      if (length < 8) break;
      const dimensions = [data.readUInt16BE(offset + 5), data.readUInt16BE(offset + 3)];
      checkDimensions(...dimensions);
      return dimensions;
    }
    offset += length;
  }
  throw new AttachmentError('Invalid JPEG frame', 'INVALID_IMAGE');
}

function decode(data, mediaType) {
  if (!mobileImageLimits.mediaTypes.includes(mediaType)) {
    throw new AttachmentError('Only PNG and JPEG images are supported', 'UNSUPPORTED_IMAGE_TYPE');
  }
  if (data.length > mobileImageLimits.maxImageBytes) {
    throw new AttachmentError('Image exceeds the 2 MiB upload limit', 'IMAGE_TOO_LARGE');
  }
  const detected = data.subarray(0, 8).equals(signature) ? png
    : data[0] === 0xff && data[1] === 0xd8 ? jpg : undefined;
  if (detected !== mediaType) throw new AttachmentError('Image data does not match its media type', 'IMAGE_TYPE_MISMATCH');
  const [width, height] = mediaType === png ? pngDimensions(data) : jpegDimensions(data);
  try {
    const image = mediaType === png ? PNG.sync.read(data) : jpeg.decode(data, {
      tolerantDecoding: false,
      maxResolutionInMP: 4.2,
      maxMemoryUsageInMB: 64,
    });
    if (image.width !== width || image.height !== height || image.data.length !== width * height * 4) {
      throw new Error('Decoded dimensions differ from the frame header');
    }
    return { data: image.data, width, height };
  } catch {
    throw new AttachmentError('Could not decode image data', 'INVALID_IMAGE');
  }
}

function dimensionsOfStoredImage(data, mediaType) {
  if (mediaType === png && data.subarray(0, 8).equals(signature)) return pngDimensions(data, true);
  if (mediaType === jpg && data[0] === 0xff && data[1] === 0xd8) {
    // The normalized JPEG encoder emits baseline JFIF without source metadata.
    let offset = 2;
    while (offset + 4 < data.length && data[offset] === 0xff) {
      const marker = data[offset + 1];
      const length = data.readUInt16BE(offset + 2);
      const next = offset + 2 + length;
      if (length < 2 || next >= data.length) break;
      if (marker === 0xda) {
        for (let cursor = data.indexOf(0xff, next); cursor >= 0; cursor = data.indexOf(0xff, cursor + 2)) {
          if (data[cursor + 1] === 0xd9 && cursor + 2 === data.length) return jpegDimensions(data);
          if (data[cursor + 1] !== 0x00) break;
        }
        break;
      }
      const jfif = marker === 0xe0 && offset === 2 && length === 16 && data.toString('ascii', offset + 4, offset + 9) === 'JFIF\0';
      if (!jfif && ![0xc0, 0xc4, 0xdb].includes(marker)) break;
      offset = next;
    }
  }
  throw new AttachmentError('Stored attachment has an unexpected format', 'ATTACHMENT_CORRUPT');
}

function reencode(image, mediaType, quality = 88) {
  return mediaType === png ? PNG.sync.write(image) : jpeg.encode(image, quality).data;
}

function resize(image, width, height) {
  if (image.width === width && image.height === height) return image;
  const data = Buffer.alloc(width * height * 4);
  for (let y = 0; y < height; y++) {
    const row = Math.floor(y * image.height / height) * image.width;
    for (let x = 0; x < width; x++) {
      const source = (row + Math.floor(x * image.width / width)) * 4;
      data.set(image.data.subarray(source, source + 4), (y * width + x) * 4);
    }
  }
  return { data, width, height };
}

function encodeWithin(image, mediaType, width, height, maxBytes, targetBytes = maxBytes) {
  do {
    const raster = resize(image, width, height);
    let withinLimit;
    for (const quality of mediaType === jpg ? [88, 72, 55] : [0]) {
      const data = reencode(raster, mediaType, quality);
      if (data.length <= targetBytes) return { data, width, height };
      if (data.length <= maxBytes && !withinLimit) withinLimit = data;
    }
    if (withinLimit) return { data: withinLimit, width, height };
    if (width === 1 && height === 1) break;
    width = Math.max(1, Math.floor(width / 2));
    height = Math.max(1, Math.floor(height / 2));
  } while (true);
  throw new AttachmentError("The image cannot fit the route's byte limit", 'IMAGE_TOO_LARGE');
}

function validateRef(ref) {
  if (!ref || typeof ref.attachmentId !== 'string' || !imageIdPattern.test(ref.attachmentId) ||
      !mobileImageLimits.mediaTypes.includes(ref.mediaType) ||
      !Number.isSafeInteger(ref.bytes) || ref.bytes < 1 || ref.bytes > mobileImageLimits.maxImageBytes) {
    throw new AttachmentError('Invalid image reference', 'INVALID_ATTACHMENT_REF');
  }
  checkDimensions(ref.width, ref.height);
}

export class MobileAttachmentStore extends AttachmentStore {
  imageLimits = mobileImageLimits;

  constructor(ctx, { directory }) {
    super(ctx);
    this.directory = directory;
  }

  async validateImage(input) {
    decode(Buffer.from(input.data), input.mediaType);
  }

  async saveImages(inputs) {
    this.validateImageBatch(inputs);
    const objects = inputs.map(input => this.prepare(input));
    const refs = [];
    for (const object of objects) refs.push(await this.publish(object));
    return refs;
  }

  async saveImage(input) {
    const signal = workspaceImageRead.getStore();
    signal?.throwIfAborted();
    return this.publish(this.prepare(input), signal);
  }

  prepare(input) {
    const { mediaType } = input;
    const image = decode(Buffer.from(input.data), mediaType);
    const { data, width, height } = encodeWithin(image, mediaType, image.width, image.height, this.imageLimits.maxImageBytes);
    const name = input.name?.split(/[/\\]/).pop()?.replace(/[\u0000-\u001f\u007f]/gu, '').trim().slice(0, 160);
    const originalDimensions = (width === image.width && height === image.height) ? undefined
      : { width: image.width, height: image.height };
    const ref = { attachmentId: digest(data), mediaType, bytes: data.length, width, height,
      ...(name ? { name } : {}), ...(originalDimensions ? { originalDimensions } : {}) };
    return { ref, data };
  }

  async publish({ ref, data }, signal) {
    const destination = join(this.directory, ref.attachmentId);
    const temporary = join(this.directory, '.' + randomUUID());
    try {
      signal?.throwIfAborted();
      await mkdir(this.directory, { recursive: true, mode: 0o700 });
      await writeFile(temporary, data, { mode: 0o600, flag: 'wx', flush: true, signal });
      try {
        // The link is the commit point for a shared, content-addressed object.
        signal?.throwIfAborted();
        await link(temporary, destination);
      } catch (error) {
        if (error.code !== 'EEXIST') throw error;
        await this.readImage(ref, signal);
      }
    } catch {
      signal?.throwIfAborted();
      throw new AttachmentError('Could not store attachment', 'ATTACHMENT_WRITE_FAILED');
    } finally {
      await unlink(temporary).catch(() => {});
    }
    return ref;
  }

  async readImage(ref, signal) {
    validateRef(ref);
    signal?.throwIfAborted();
    let handle;
    let data;
    try {
      handle = await open(join(this.directory, ref.attachmentId), constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
      const stat = await handle.stat();
      if (!stat.isFile() || stat.size !== ref.bytes) {
        throw new AttachmentError('Stored attachment has an unexpected size', 'ATTACHMENT_CORRUPT');
      }
      data = Buffer.alloc(ref.bytes);
      let offset = 0;
      while (offset < data.length) {
        const { bytesRead } = await handle.read(data, offset, data.length - offset, offset);
        if (bytesRead === 0) break;
        offset += bytesRead;
      }
      if (offset !== ref.bytes || digest(data) !== ref.attachmentId) {
        throw new AttachmentError('Stored attachment failed its integrity check', 'ATTACHMENT_CORRUPT');
      }
    } catch (error) {
      if (error instanceof AttachmentError) throw error;
      const code = error.code === 'ENOENT' ? 'ATTACHMENT_NOT_FOUND' : 'ATTACHMENT_READ_FAILED';
      throw new AttachmentError('Could not open attachment', code);
    } finally {
      await handle?.close();
    }
    signal?.throwIfAborted();
    const dimensions = dimensionsOfStoredImage(data, ref.mediaType);
    if (dimensions[0] !== ref.width || dimensions[1] !== ref.height) {
      throw new AttachmentError('Attachment dimensions do not match', 'ATTACHMENT_CORRUPT');
    }
    return { ref, data };
  }

  async readImageRequest(ref, target, signal) {
    const stored = await this.readImage(ref, signal);
    const scale = Math.min(1, target.width / ref.width, target.height / ref.height);
    const width = Math.max(1, Math.floor(ref.width * scale));
    const height = Math.max(1, Math.floor(ref.height * scale));
    const { maxImageBytes, imageTargetBytes } = target;
    const reuseLimit = ref.mediaType === jpg ? imageTargetBytes : maxImageBytes;
    const projected = width === ref.width && height === ref.height && ref.bytes <= reuseLimit
      ? { data: stored.data, width, height }
      : encodeWithin(decode(stored.data, ref.mediaType), ref.mediaType, width, height, maxImageBytes, imageTargetBytes);
    signal?.throwIfAborted();
    const variantId = digest(JSON.stringify([2, ref.attachmentId, ref.mediaType, target.width, target.height, maxImageBytes, imageTargetBytes]));
    return { ...projected, variantId, attachment: ref,
      mediaType: ref.mediaType, bytes: projected.data.length, depth: 'uchar', space: 'srgb', hasAlpha: ref.mediaType === png };
  }

  async removeUnreferencedImages(ids) {
    if (ids.size === 0) return;
    try {
      if (await realpath(this.directory) !== this.directory || !(await lstat(this.directory)).isDirectory()) {
        throw new Error('Invalid private image directory');
      }
    } catch (error) {
      if (error.code === 'ENOENT') return;
      throw error;
    }
    const files = [];
    for (const id of ids) {
      if (!imageIdPattern.test(id)) throw new Error('Invalid image identity');
      const path = join(this.directory, id);
      try {
        const info = await lstat(path);
        if (!info.isFile() || info.nlink !== 1) throw new Error('Expected a private regular image object');
        files.push(path);
      } catch (error) {
        if (error.code !== 'ENOENT') throw error;
      }
    }
    for (const path of files) await unlink(path);
    if (process.platform === 'linux') {
      const directory = await open(this.directory, 'r');
      try { await directory.sync(); }
      finally { await directory.close(); }
    }
  }
}

export function journalImages(events) {
  const refs = new Map();
  function collect(content) {
    if (!Array.isArray(content)) return;
    for (const block of content) {
      if (block?.type !== 'image') continue;
      const ref = block.attachment;
      validateRef(ref);
      const prior = refs.get(ref.attachmentId);
      if (prior && (prior.bytes !== ref.bytes || prior.mediaType !== ref.mediaType ||
          prior.width !== ref.width || prior.height !== ref.height)) {
        throw new AttachmentError('Conflicting journal image references', 'INVALID_ATTACHMENT_REF');
      }
      refs.set(ref.attachmentId, ref);
    }
  }
  for (const { type, data } of events) {
    if (type === 'user/message') collect(data?.content);
    if (type === 'tool/result') collect(data?.message?.content);
    if (type === 'agent/inbox/spliced' && Array.isArray(data?.inserted)) {
      for (const message of data.inserted) collect(message?.content);
    }
  }
  return refs;
}

export function keepReferencedImages(events, candidates) {
  for (const event of events) {
    // Keep references in every event shape, including older projection or request records.
    const pending = [event.data];
    while (pending.length > 0 && candidates.size > 0) {
      const value = pending.pop();
      if (!value || typeof value !== 'object') continue;
      if (Object.hasOwn(value, 'attachmentId')) candidates.delete(value.attachmentId);
      for (const child of Object.values(value)) {
        if (child && typeof child === 'object') pending.push(child);
      }
    }
    if (candidates.size === 0) return;
  }
}

export async function appendArchiveImages(store, archive, limit) {
  const refs = journalImages(archive.events);
  if (refs.size === 0) return archive;
  let total = Buffer.byteLength(JSON.stringify(archive));
  const images = [];
  for (const ref of refs.values()) {
    total += 4 * Math.ceil(ref.bytes / 3);
    if (total > limit) throw new Error('The session archive exceeds the 14 MiB transfer limit');
    const { data } = await store.readImage(ref);
    images.push({ attachmentId: ref.attachmentId, data: data.toString('base64') });
  }
  return { ...archive, version: 2, images };
}

export async function restoreArchiveImages(store, archive, events) {
  const refs = journalImages(events);
  if (archive.version === 1 && refs.size === 0) return;
  if (archive.version !== 2 || refs.size === 0 || !Array.isArray(archive.images) || archive.images.length !== refs.size) {
    throw new Error('Missing or unexpected session archive images');
  }
  const objects = [];
  for (const image of archive.images) {
    const ref = refs.get(image?.attachmentId);
    if (!ref || typeof image.data !== 'string' || image.data.length !== 4 * Math.ceil(ref.bytes / 3)) {
      throw new Error('Invalid session archive image');
    }
    refs.delete(ref.attachmentId);
    const data = Buffer.from(image.data, 'base64');
    if (data.length !== ref.bytes || digest(data) !== ref.attachmentId || data.toString('base64') !== image.data) {
      throw new Error('Session archive image failed its integrity check');
    }
    const [width, height] = dimensionsOfStoredImage(data, ref.mediaType);
    if (width !== ref.width || height !== ref.height) throw new Error('Invalid session archive image dimensions');
    decode(data, ref.mediaType);
    objects.push({ ref, data });
  }
  for (const object of objects) await store.publish(object);
}
