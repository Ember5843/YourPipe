import { socket } from '@kit.NetworkKit';
import { SabrProtocolException } from 'youtube_core';
import { DashSession, StreamResource } from '../proxy/SessionStore';
import { encodeUtf8 } from '../proxy/ProxyEncoding';
import { SabrReadTimeoutError, SabrTrackBuffer } from './SabrTrackBuffer';
import Logger from '../utils/Logger';

const TAG = '[SabrDashProxy]';

function xml(value: string): string {
  return value.replace(/&/g, '&amp;').replace(/"/g, '&quot;')
    .replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

/**
 * Kinds no retry can fix for this session: the attestation budget is spent, the
 * reload budget is exhausted, the player URL expired/was forbidden, proxy auth
 * failed, or the protocol itself is broken. Transient kinds ('protection' /
 * 'no_media' / 'network' / 'segment_unavailable') keep the 502 retry path;
 * 'closed' / 'beyond_end' have their own handling.
 */
function isTerminalSabrKind(kind: string): boolean {
  return kind === 'attestation_required' || kind === 'reload_exhausted'
    || kind === 'redirect' || kind === 'protocol'
    || kind === 'url_expired' || kind === 'proxy_auth';
}

function durationIso(durationMs: number): string {
  const safe = Math.max(1, Math.floor(durationMs));
  const seconds = Math.floor(safe / 1000);
  const millis = String(safe % 1000).padStart(3, '0');
  return `PT${seconds}.${millis}S`;
}

function segmentTimeline(buffer: SabrTrackBuffer, durationMs: number,
  fallbackDurationMs: number): string {
  const startSeq = buffer.getStartSegment();
  const ptoMs = buffer.getPresentationTimeOffsetMs();
  const ptoAttr = ptoMs > 0 ? ` presentationTimeOffset="${ptoMs}"` : '';
  const end = buffer.getEndSegment();
  if (end < startSeq || durationMs <= 0) {
    Logger.warn(TAG, `fallback timeline itag=${buffer.getItag()} start=${startSeq} end=${end} `
      + `durationMs=${durationMs} segmentDurationMs=${fallbackDurationMs}`);
    return `<SegmentTemplate timescale="1000" startNumber="${startSeq}"${ptoAttr} duration="${fallbackDurationMs}" `
      + 'initialization="init" media="$Number$"/>';
  }

  // Post-live DVR has no SIDX index: emit a compressed uniform-duration timeline from
  // LIVE_METADATA + FORMAT_INITIALIZATION_METADATA (PipePipe SabrDashMediaSource parity).
  if (buffer.isPostLive() && !buffer.hasSegmentIndex()) {
    const segDur = Math.max(1, buffer.getLiveSegmentDurationMs());
    const startMs = Math.max(0, buffer.getSegmentStartMs(startSeq));
    const count = end - startSeq + 1;
    const repeatAttr = count > 1 ? ` r="${count - 1}"` : '';
    Logger.info(TAG, `post-live timeline itag=${buffer.getItag()} start=${startSeq} end=${end} durMs=${segDur} ptoMs=${ptoMs}`);
    return `<SegmentTemplate timescale="1000" startNumber="${startSeq}"${ptoAttr} `
      + 'initialization="init" media="$Number$"><SegmentTimeline>'
      + `<S t="${startMs}" d="${segDur}"${repeatAttr}/></SegmentTimeline></SegmentTemplate>`;
  }

  // Long videos routinely exceed 10,000 video segments. Falling back to a fixed duration here
  // makes DASH choose a sequence from the synthetic duration instead of the real SIDX timeline;
  // the error accumulates into hours near the end of a 24-hour video. Preserve the exact SIDX
  // mapping and compress only truly contiguous, equal-duration runs with DASH's r attribute.
  const entries: string[] = [];
  let runStartMs = 0;
  let runDurationMs = 0;
  let runRepeat = 0;
  let expectedNextStartMs = 0;
  const flushRun = (): void => {
    if (runDurationMs <= 0) return;
    entries.push(`<S t="${runStartMs}" d="${runDurationMs}"`
      + (runRepeat > 0 ? ` r="${runRepeat}"` : '') + '/>');
  };
  for (let sequence = startSeq; sequence <= end; sequence++) {
    const startMs = Math.max(0, buffer.getSegmentStartMs(sequence));
    const endMs = buffer.getSegmentEndMs(sequence);
    const segmentDurationMs = Math.max(1, endMs - startMs);
    if (sequence > startSeq && startMs === expectedNextStartMs
      && segmentDurationMs === runDurationMs) {
      runRepeat++;
    } else {
      flushRun();
      runStartMs = startMs;
      runDurationMs = segmentDurationMs;
      runRepeat = 0;
    }
    expectedNextStartMs = startMs + segmentDurationMs;
  }
  flushRun();
  Logger.info(TAG, `exact timeline itag=${buffer.getItag()} segments=${end - startSeq + 1} runs=${entries.length}`);
  return `<SegmentTemplate timescale="1000" startNumber="${startSeq}"${ptoAttr} `
    + 'initialization="init" media="$Number$"><SegmentTimeline>'
    + entries.join('') + '</SegmentTimeline></SegmentTemplate>';
}

function adaptation(kind: string, resource: StreamResource, buffer: SabrTrackBuffer,
  durationMs: number): string {
  const isAudio = kind === 'audio';
  const mime = resource.mimeType || (isAudio ? 'audio/mp4' : 'video/mp4');
  let representation = `<AdaptationSet id="${buffer.getItag()}" contentType="${kind}" `
    + `mimeType="${xml(mime)}" segmentAlignment="true" startWithSAP="1">`
    + `<Representation id="${buffer.getItag()}" bandwidth="${Math.max(1, resource.bitrate)}"`;
  if (resource.codecs) {
    representation += ` codecs="${xml(resource.codecs)}"`;
  }
  if (isAudio) {
    representation += ' audioSamplingRate="48000"';
  } else {
    representation += ` width="${Math.max(1, resource.width)}" height="${Math.max(1, resource.height)}"`;
    if (resource.fps > 0) {
      representation += ` frameRate="${resource.fps}"`;
    }
  }
  representation += `><BaseURL>sabr/${kind}/</BaseURL>`
    + segmentTimeline(buffer, durationMs, isAudio ? 10000 : 5000)
    + '</Representation></AdaptationSet>';
  return representation;
}

export function buildSabrDashManifest(session: DashSession): string {
  if (!session.sabrVideoBuffer || !session.sabrAudioBuffer) {
    return '';
  }
  const postLiveDur = session.sabrVideoBuffer.isPostLive()
    ? (session.sabrVideoBuffer.getPostLiveDurationMs() || session.sabrAudioBuffer.getPostLiveDurationMs())
    : 0;
  const durationMs = Math.max(1, postLiveDur > 0 ? postLiveDur : session.durationMs);
  return '<?xml version="1.0" encoding="UTF-8"?>'
    + '<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" '
    + 'profiles="urn:mpeg:dash:profile:isoff-on-demand:2011" minBufferTime="PT1.5S" '
    + `mediaPresentationDuration="${durationIso(durationMs)}">`
    + '<Period id="0" start="PT0S">'
    + adaptation('video', session.video, session.sabrVideoBuffer, durationMs)
    + adaptation('audio', session.audio, session.sabrAudioBuffer, durationMs)
    + '</Period></MPD>';
}

export async function serveSabrDashSegment(conn: socket.TCPSocketConnection,
  buffer: SabrTrackBuffer, segmentName: string, mimeType: string, headOnly: boolean,
  session: DashSession): Promise<void> {
  const init = segmentName === 'init';
  const sequence = init ? -1 : parseInt(segmentName, 10);
  const minSeq = buffer.getStartSegment();
  if (!init && (!Number.isFinite(sequence) || sequence < minSeq)) {
    await conn.send({ data: encodeUtf8('HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n') });
    return;
  }
  let data: Uint8Array | undefined;
  if (headOnly) {
    // HEAD must not fetch the whole upstream segment just to discard the body:
    // answer from cached segment metadata when it is already held locally.
    const cachedLen = buffer.peekSegmentLength(init, sequence);
    if (cachedLen >= 0) {
      const headHeader = 'HTTP/1.1 200 OK\r\n'
        + `Content-Type: ${mimeType || 'application/octet-stream'}\r\n`
        + `Content-Length: ${cachedLen}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n`;
      await conn.send({ data: encodeUtf8(headHeader) });
      return;
    }
    Logger.debug(TAG, `HEAD without cached metadata itag=${buffer.getItag()} seq=${sequence} — upstream read fallback`);
  }
  try {
    data = await buffer.readSegment(init, sequence);
  } catch (e) {
    if (e instanceof SabrReadTimeoutError) {
      // Overall read budget exhausted (UMP server backoff outwaited us). Answer
      // 504 so MPV fails this request fast and retries per its own reconnect
      // policy instead of blocking on the loopback for minutes.
      Logger.warn(TAG, `read timeout → 504 itag=${buffer.getItag()} seq=${sequence}`);
      await conn.send({ data: encodeUtf8('HTTP/1.1 504 Gateway Timeout\r\nContent-Length: 0\r\nConnection: close\r\n\r\n') });
      return;
    }
    if (e instanceof SabrProtocolException && e.kind === 'closed') {
      // Session destroyed mid-read (destroySession → lease abort) — quiet
      // teardown, the connection close is the only answer MPV needs.
      Logger.debug(TAG, `read aborted (session closed) itag=${buffer.getItag()} seq=${sequence}`);
      return;
    }
    if (e instanceof SabrProtocolException && e.kind === 'network') {
      // In-pump network retry budget exhausted (link down longer than the
      // budget). 502 tells FFmpeg this fetch failed terminally; its reconnect
      // logic plus the controller recovery ladder take over from here.
      Logger.warn(TAG, `upstream network failure → 502 itag=${buffer.getItag()} seq=${sequence}`);
      await conn.send({ data: encodeUtf8('HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n') });
      return;
    }
    if (e instanceof SabrProtocolException && (e.kind === 'url_expired' || e.kind === 'proxy_auth')) {
      // Typed stream error: record on the loopback session so the controller
      // error ladder classifies MPV's read failure as url_expired/proxy_auth
      // (PipePipe InvalidResponseCodeException 403/407 parity). 403 makes MPV
      // fail the fetch instead of reconnecting into a spinner.
      session.streamError = e.kind === 'url_expired' ? 'url_expired' : 'proxy_auth';
      Logger.error(TAG, `terminal SABR ${e.kind} → 403 itag=${buffer.getItag()} seq=${sequence} `
        + `error=${e.message}`);
      try {
        await conn.send({ data: encodeUtf8('HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n') });
      } catch (_sendErr) {
        // Socket already gone — nothing left to answer.
      }
      return;
    }
    if (e instanceof SabrProtocolException && isTerminalSabrKind(e.kind)) {
      // Terminal for this session (attestation budget spent, reload exhausted,
      // redirect/protocol error): retrying can never succeed, and a 5xx would
      // make MPV reconnect forever behind a "still waiting" spinner. 403 fails
      // the fetch so the player surfaces a real error instead.
      Logger.error(TAG, `terminal SABR failure → 403 itag=${buffer.getItag()} seq=${sequence} `
        + `kind=${e.kind} error=${e.message}`);
      try {
        await conn.send({ data: encodeUtf8('HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n') });
      } catch (_sendErr) {
        // Socket already gone — nothing left to answer.
      }
      return;
    }
    // Never leave MPV with a bare connection close: an unclassifiable read
    // failure still deserves an explicit HTTP status.
    const message = e instanceof Error ? e.message : String(e);
    Logger.error(TAG, `segment read failed → 502 itag=${buffer.getItag()} seq=${sequence} error=${message}`);
    try {
      await conn.send({ data: encodeUtf8('HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n') });
    } catch (_sendErr) {
      // Socket already gone — nothing left to answer.
    }
    return;
  }
  if (!data) {
    Logger.info(TAG, `EOF itag=${buffer.getItag()} seq=${sequence} end=${buffer.getEndSegment()}`);
    await conn.send({ data: encodeUtf8('HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n') });
    return;
  }
  const header = 'HTTP/1.1 200 OK\r\n'
    + `Content-Type: ${mimeType || 'application/octet-stream'}\r\n`
    + `Content-Length: ${data.length}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n`;
  await conn.send({ data: encodeUtf8(header) });
  if (!headOnly && data.length > 0) {
    await conn.send({ data: data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength) as ArrayBuffer });
    buffer.markServed(init, sequence);
  }
}
