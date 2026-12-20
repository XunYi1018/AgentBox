// AgentBox Layer-1 多模态 ACP 附件直通模块（上游扩展缝）。
//
// 职责：
// 1. 解除仅传输 `image` 块且丢弃 `audio` / `embeddedContext` 的能力阉割，让
//    Antigravity（Gemini 4 / Helium / Claude 5.5）及其他支持多模态的 ACP Agent
//    能原生接收音频（wav/mp3/m4a/ogg/flac/aac/opus）、PDF、视频（mp4/webm/mov）
//    以及经 putFile 上传的高清原图（含 HEIC/HEIF）。
// 2. 严格限制仅读取位于当前会话 `<cwd>/.dsh-go/uploads/` 目录内的已上传文件
//    （realpath 边界防目录穿越），按能力与字节预算安全内联，超出时平滑保留文件路径。
import { existsSync, realpathSync, statSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { basename, extname, join, resolve, sep } from 'node:path';
import { pathToFileURL } from 'node:url';

const UPLOADED_FILE_PREFIX = 'Attached file: ';

/** 单文件内联上限（避免单条 JSON-RPC 帧过大导致子进程 OOM）。 */
export const MAX_INLINE_IMAGE_FILE_BYTES = 10 * 1024 * 1024;
export const MAX_INLINE_AUDIO_FILE_BYTES = 20 * 1024 * 1024;
export const MAX_INLINE_RESOURCE_FILE_BYTES = 25 * 1024 * 1024;
export const MAX_TOTAL_INLINE_MULTIMODAL_BYTES = 32 * 1024 * 1024;

const EXT_MEDIA = new Map([
  // Images
  ['.png', { kind: 'image', mimeType: 'image/png' }],
  ['.jpg', { kind: 'image', mimeType: 'image/jpeg' }],
  ['.jpeg', { kind: 'image', mimeType: 'image/jpeg' }],
  ['.webp', { kind: 'image', mimeType: 'image/webp' }],
  ['.gif', { kind: 'image', mimeType: 'image/gif' }],
  // HEIC/HEIF：走 embeddedContext resource（agy 原生支持 image/heic）
  ['.heic', { kind: 'resource', mimeType: 'image/heic' }],
  ['.heif', { kind: 'resource', mimeType: 'image/heif' }],
  // Audio（ACP AudioContentBlock，agy 原生宣告 promptCapabilities.audio: true）
  ['.wav', { kind: 'audio', mimeType: 'audio/wav' }],
  ['.mp3', { kind: 'audio', mimeType: 'audio/mpeg' }],
  ['.mpeg', { kind: 'audio', mimeType: 'audio/mpeg' }],
  ['.m4a', { kind: 'audio', mimeType: 'audio/mp4' }],
  ['.aac', { kind: 'audio', mimeType: 'audio/aac' }],
  ['.ogg', { kind: 'audio', mimeType: 'audio/ogg' }],
  ['.oga', { kind: 'audio', mimeType: 'audio/ogg' }],
  ['.opus', { kind: 'audio', mimeType: 'audio/opus' }],
  ['.flac', { kind: 'audio', mimeType: 'audio/flac' }],
  ['.aiff', { kind: 'audio', mimeType: 'audio/aiff' }],
  // PDF & Video（ACP EmbeddedResourceContentBlock，agy 原生宣告 promptCapabilities.embeddedContext: true）
  ['.pdf', { kind: 'resource', mimeType: 'application/pdf' }],
  ['.mp4', { kind: 'resource', mimeType: 'video/mp4' }],
  ['.webm', { kind: 'resource', mimeType: 'video/webm' }],
  ['.mov', { kind: 'resource', mimeType: 'video/quicktime' }],
  ['.mpg', { kind: 'resource', mimeType: 'video/mpeg' }],
  ['.3gp', { kind: 'resource', mimeType: 'video/3gpp' }],
]);

/** 从消息末尾提取由 App `withUploadedFiles()` 附加的文件路径列表。 */
export function extractUploadedFilePaths(text) {
  if (typeof text !== 'string' || !text.includes(UPLOADED_FILE_PREFIX)) return [];
  const lines = text.split(/\r?\n/u);
  const paths = [];
  for (let i = lines.length - 1; i >= 0; i--) {
    const line = lines[i];
    if (line.startsWith(UPLOADED_FILE_PREFIX)) {
      const p = line.slice(UPLOADED_FILE_PREFIX.length).trim();
      if (p) paths.unshift(p);
    } else if (paths.length > 0 && line.trim() === '') {
      break;
    } else if (paths.length > 0) {
      break;
    }
  }
  return paths;
}

/** 根据文件头魔数优先校验常见图片/音频/PDF/视频类型，回退到扩展名映射。 */
export function detectMultimodalMedia(filePath, headBytes) {
  if (headBytes && headBytes.length >= 12) {
    if (headBytes[0] === 0x89 && headBytes[1] === 0x50 && headBytes[2] === 0x4e && headBytes[3] === 0x47) {
      return { kind: 'image', mimeType: 'image/png' };
    }
    if (headBytes[0] === 0xff && headBytes[1] === 0xd8 && headBytes[2] === 0xff) {
      return { kind: 'image', mimeType: 'image/jpeg' };
    }
    if (headBytes.subarray(0, 6).toString('latin1') === 'GIF87a' || headBytes.subarray(0, 6).toString('latin1') === 'GIF89a') {
      return { kind: 'image', mimeType: 'image/gif' };
    }
    if (headBytes.subarray(0, 4).toString('latin1') === 'RIFF' && headBytes.subarray(8, 12).toString('latin1') === 'WEBP') {
      return { kind: 'image', mimeType: 'image/webp' };
    }
    if (headBytes.subarray(0, 4).toString('latin1') === 'RIFF' && headBytes.subarray(8, 12).toString('latin1') === 'WAVE') {
      return { kind: 'audio', mimeType: 'audio/wav' };
    }
    if (headBytes.subarray(0, 5).toString('latin1') === '%PDF-') {
      return { kind: 'resource', mimeType: 'application/pdf' };
    }
    if (headBytes.subarray(0, 4).toString('latin1') === 'fLaC') {
      return { kind: 'audio', mimeType: 'audio/flac' };
    }
    if (headBytes.subarray(0, 4).toString('latin1') === 'OggS') {
      return { kind: 'audio', mimeType: 'audio/ogg' };
    }
    if (headBytes.subarray(0, 3).toString('latin1') === 'ID3') {
      return { kind: 'audio', mimeType: 'audio/mpeg' };
    }
  }
  const ext = extname(filePath || '').toLowerCase();
  return EXT_MEDIA.get(ext) ?? null;
}

/** 校验目标文件严格位于当前会话 `<cwd>/.dsh-go/uploads/` 内（防路径遍历）。 */
function resolveSafeUploadPath(cwd, rawPath) {
  if (!cwd || !rawPath) return null;
  const uploadsDir = join(cwd, '.dsh-go', 'uploads');
  if (!existsSync(uploadsDir) || !existsSync(rawPath)) return null;
  try {
    const realRoot = realpathSync(uploadsDir);
    const realFile = realpathSync(resolve(rawPath));
    if (realFile === realRoot || !realFile.startsWith(realRoot + sep)) return null;
    const st = statSync(realFile);
    if (!st.isFile() || st.size <= 0) return null;
    return { path: realFile, size: st.size };
  } catch {
    return null;
  }
}

/**
 * 将随消息经 `putFile` 上传至 `<cwd>/.dsh-go/uploads/` 的多模态文件
 * 转换为目标 ACP Agent 原生支持的内容块（`image` / `audio` / `resource`）。
 *
 * 绝不抛错阻断发送：任一文件无法读取或超出内联上限时，自动保留原文本路径引用。
 */
export async function buildUploadedMultimodalBlocks(text, cwd, promptCapabilities, signal) {
  const caps = promptCapabilities && typeof promptCapabilities === 'object' ? promptCapabilities : {};
  const supportsImage = caps.image === true;
  const supportsAudio = caps.audio === true;
  const supportsEmbedded = caps.embeddedContext === true;
  if (!supportsImage && !supportsAudio && !supportsEmbedded) return [];

  const filePaths = extractUploadedFilePaths(text);
  if (filePaths.length === 0) return [];

  const blocks = [];
  let totalBytes = 0;

  for (const rawPath of filePaths) {
    if (signal?.aborted) break;
    const safe = resolveSafeUploadPath(cwd, rawPath);
    if (!safe) continue;

    // 先以扩展名快速预筛，避免对巨大无关二进制文件做整文件读盘
    const extGuess = EXT_MEDIA.get(extname(safe.path).toLowerCase()) ?? null;
    const maxCap = Math.max(MAX_INLINE_IMAGE_FILE_BYTES, MAX_INLINE_AUDIO_FILE_BYTES, MAX_INLINE_RESOURCE_FILE_BYTES);
    if (safe.size > maxCap || totalBytes + safe.size > MAX_TOTAL_INLINE_MULTIMODAL_BYTES) continue;
    if (extGuess) {
      if (extGuess.kind === 'image' && (!supportsImage || safe.size > MAX_INLINE_IMAGE_FILE_BYTES)) continue;
      if (extGuess.kind === 'audio' && (!supportsAudio || safe.size > MAX_INLINE_AUDIO_FILE_BYTES)) continue;
      if (extGuess.kind === 'resource' && (!supportsEmbedded || safe.size > MAX_INLINE_RESOURCE_FILE_BYTES)) continue;
    }

    let bytes;
    try {
      bytes = await readFile(safe.path, { signal });
    } catch {
      continue;
    }
    if (signal?.aborted) break;

    const media = detectMultimodalMedia(safe.path, bytes.subarray(0, 16));
    if (!media) continue;

    if (media.kind === 'image') {
      if (!supportsImage || bytes.length > MAX_INLINE_IMAGE_FILE_BYTES) continue;
      totalBytes += bytes.length;
      blocks.push({
        type: 'image',
        data: bytes.toString('base64'),
        mimeType: media.mimeType,
      });
    } else if (media.kind === 'audio') {
      if (!supportsAudio || bytes.length > MAX_INLINE_AUDIO_FILE_BYTES) continue;
      totalBytes += bytes.length;
      blocks.push({
        type: 'audio',
        data: bytes.toString('base64'),
        mimeType: media.mimeType,
      });
    } else if (media.kind === 'resource') {
      if (!supportsEmbedded || bytes.length > MAX_INLINE_RESOURCE_FILE_BYTES) continue;
      totalBytes += bytes.length;
      blocks.push({
        type: 'resource',
        resource: {
          uri: pathToFileURL(safe.path).href,
          mimeType: media.mimeType,
          blob: bytes.toString('base64'),
        },
      });
    }
  }

  return blocks;
}

/** 汇总 ACP `promptCapabilities` 为客户端可展示的模态摘要。 */
export function summarizeModalities(promptCapabilities) {
  const caps = promptCapabilities && typeof promptCapabilities === 'object' ? promptCapabilities : {};
  return {
    image: caps.image === true,
    audio: caps.audio === true,
    embeddedContext: caps.embeddedContext === true,
  };
}

/** 安全文件名提取（仅日志/展示用）。 */
export function uploadDisplayName(filePath) {
  return basename(filePath || '');
}
