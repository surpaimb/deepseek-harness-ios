import { Readable, Writable } from 'node:stream';
import { reviewedImageRoute } from './reviewed-image-studio.mjs';

export const galleryImageLimit = 16;
export const galleryByteLimit = 8 * 1024 * 1024;
export const galleryZIPLimit = galleryByteLimit + 16 * 1024;
const generatedName = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\.(png|jpe?g)$/i;
const pngSignature = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);
const path = '/plugins/dsh-image-gen/zip';

function invalidSelection() { throw new Error('Choose between 1 and 16 selected gallery PNG or JPEG files totaling up to 8 MiB'); }

export function matchesStillImage(data, mediaType, width, height) {
  if (mediaType === 'image/png') {
    return data.length >= 45 && data.subarray(0, 8).equals(pngSignature) && data.readUInt32BE(8) === 13 &&
      data.toString('ascii', 12, 16) === 'IHDR' && data.readUInt32BE(16) === width && data.readUInt32BE(20) === height;
  }
  if (mediaType !== 'image/jpeg' || data.length < 4 || data.readUInt16BE(0) !== 0xffd8 ||
      data.readUInt16BE(data.length - 2) !== 0xffd9) return false;
  for (let offset = 2; offset + 8 < data.length;) {
    if (data[offset++] !== 0xff) break;
    while (data[offset] === 0xff) offset++;
    const marker = data[offset++];
    if (marker === 0xda || marker === 0xd9 || offset + 8 >= data.length) break;
    const length = data.readUInt16BE(offset);
    if (length < 2 || offset + length > data.length) break;
    if ([0xc0, 0xc1, 0xc2].includes(marker)) {
      return length >= 8 && data.readUInt16BE(offset + 5) === width && data.readUInt16BE(offset + 3) === height;
    }
    offset += length;
  }
  return false;
}

export function gallerySnapshots(images) {
  if (!Array.isArray(images) || images.length < 1 || images.length > galleryImageLimit) return invalidSelection();
  const names = new Set();
  let remaining = galleryByteLimit;
  return images.map((image, index) => {
    if (!image || Object.keys(image).length !== 5 || typeof image.name !== 'string') return invalidSelection();
    const { name, mediaType, width, height, base64 } = image;
    const match = generatedName.exec(name);
    const kind = match?.[1].toLowerCase();
    if (!kind || (kind === 'png' ? 'image/png' : 'image/jpeg') !== mediaType || names.has(name.toLowerCase()) ||
        !Number.isInteger(width) || !Number.isInteger(height) || width < 1 || width > 4096 || height < 1 || height > 4096 ||
        width * height > 12_000_000 || typeof base64 !== 'string' || base64.length > 4 * Math.ceil(remaining / 3)) return invalidSelection();
    const data = Buffer.from(base64, 'base64');
    if (data.length > remaining || data.toString('base64') !== base64 || !matchesStillImage(data, mediaType, width, height)) return invalidSelection();
    remaining -= data.length;
    names.add(name.toLowerCase());
    return { name, attachment: { attachmentId: `gallery-item-${index}`, bytes: data.length, mediaType, width, height }, data };
  });
}

class GalleryZIPResponse extends Writable {
  constructor() {
    super();
    this.chunks = [];
    this.size = 0;
    this.on('error', () => {});
  }

  writeHead(status, headers) {
    this.headersSent = true;
    this.status = status;
    this.headers = headers;
  }

  _write(chunk, _encoding, callback) {
    this.size += chunk.length;
    if (this.size > galleryZIPLimit) return callback(new Error('The original gallery ZIP exceeded its output limit'));
    this.chunks.push(chunk);
    callback();
  }
}

export function imageGalleryZIPServices(context, images) {
  const snapshots = new Map(images.map(image => [image.attachment.attachmentId, image]));
  const archiveRequest = images.map(({ name, attachment }) => ({ name, attachment }));
  const request = Object.assign(Readable.from([new URLSearchParams({ items: JSON.stringify(archiveRequest) }).toString()]), {
    method: 'POST', url: path,
    headers: Object.freeze({ host: 'embedded.invalid', 'content-type': 'application/x-www-form-urlencoded' }),
  });
  const exported = new Set();
  const read = reviewedImageRoute(context, request, {
    imageLimits: { maxImageBytes: galleryByteLimit },
    async readImage(attachment) {
      const image = snapshots.get(attachment?.attachmentId);
      if (!image || exported.has(attachment.attachmentId) ||
          !Object.entries(image.attachment).every(([key, value]) => attachment[key] === value)) {
        throw new Error('This attachment was not part of the approved gallery selection');
      }
      exported.add(attachment.attachmentId);
      return { data: image.data };
    },
  });
  return async () => {
    const response = new GalleryZIPResponse();
    await read(response);
    const disposition = response.headers?.['content-disposition'];
    const filename = /^attachment; filename="(dsh-gallery-\d{8}\.zip)"$/.exec(disposition)?.[1];
    const bytes = Buffer.concat(response.chunks);
    const end = bytes.length - 22;
    if (!response.writableFinished || response.status !== 200 || response.headers?.['content-type'] !== 'application/zip' ||
        !filename || exported.size !== images.length || end < 4 || bytes.readUInt32LE(0) !== 0x04034b50 ||
        bytes.readUInt32LE(end) !== 0x06054b50 || bytes.readUInt16LE(end + 10) !== images.length) {
      throw new Error('The original gallery route did not produce a complete archive of the selected images');
    }
    return { filename, data: bytes, imageCount: images.length };
  };
}
