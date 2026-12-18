import { createServer } from 'node:http';
import { once } from 'node:events';
import { writeFile } from 'node:fs/promises';

function stream(response, delta, finish_reason) {
  response.writeHead(200, { 'Content-Type': 'text/event-stream' });
  const frame = {
    id: 'ffmpeg-fixture',
    object: 'chat.completion.chunk',
    created: 1770000000,
    model: 'ffmpeg-fixture',
    choices: [{ index: 0, delta: { role: 'assistant', ...delta }, finish_reason }],
  };
  response.end('data: ' + JSON.stringify(frame) + '\n\ndata: [DONE]\n\n');
}

const server = createServer(async (request, response) => {
  if (request.method !== 'POST' || request.url !== '/v1/chat/completions' ||
      request.headers.authorization !== 'Bearer fixture-key') {
    response.writeHead(404).end();
    return;
  }
  try {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    const { messages, tools } = JSON.parse(Buffer.concat(chunks));
    const last = messages.at(-1);
    const promptIncludes = text => messages.some(message => message.role === 'user' &&
      JSON.stringify(message.content).includes(text));
    const isProbe = promptIncludes('approve media');
    const isUnselected = promptIncludes('unselected media');
    const isFrame = promptIncludes('export media frame');
    const isVideo = promptIncludes('transcode media video');
    const isEncodedAudio = promptIncludes('encode media audio');
    const audioEdit = promptIncludes('ffmpeg audio edit');
    const audioTrack = promptIncludes('ffmpeg audio track');
    const videoWindow = promptIncludes('ffmpeg video window');
    const videoPad = promptIncludes('ffmpeg video pad');
    const videoCadence = promptIncludes('ffmpeg video cadence');
    const concat = promptIncludes('ffmpeg concat');
    const timestampedFrame = promptIncludes('ffmpeg timestamped PNG');
    const denyCommand = promptIncludes('deny ffmpeg command') || promptIncludes('deny ffmpeg audio edit') ||
      promptIncludes('deny ffmpeg video window') || promptIncludes('deny ffmpeg audio track') ||
      promptIncludes('deny ffmpeg video pad') || promptIncludes('deny ffmpeg video cadence') ||
      promptIncludes('deny ffmpeg concat') || promptIncludes('deny ffmpeg timestamped PNG');
    const probeCommand = promptIncludes('approve ffprobe command');
    const convertCommand = promptIncludes('approve ffmpeg command');
    if (denyCommand || probeCommand || convertCommand || audioEdit || audioTrack || videoWindow || videoPad || videoCadence || concat || timestampedFrame) {
      if (last?.role === 'tool') {
        let answer;
        if (denyCommand) {
          if (last.content.includes('outputPath')) throw new Error('Denied command executed');
          answer = 'command denial verified';
        } else {
          const result = JSON.parse(last.content);
          if (result.exitCode !== 0) throw new Error('Approved media command failed');
          if (probeCommand) {
            const probe = JSON.parse(result.stdout);
            if (probe.format?.filename !== 'workspace-input' || !probe.streams?.some(track => track.codec_name === 'h264')) {
              throw new Error('Unexpected upstream probe metadata');
            }
            answer = 'command probe verified';
          } else {
            const expected = concat ? 'media-results/approved-concat.mp4' : videoCadence ? 'media-results/approved-cadence.mp4' :
              videoPad ? 'media-results/approved-pad.png' : videoWindow ? 'media-results/approved-window.mp4' :
              audioEdit ? 'media-results/approved-edit.wav' : audioTrack ? 'media-results/approved-track.wav' :
              timestampedFrame ? 'media-results/approved-timestamped.png' : 'media-results/approved-command.png';
            if (result.outputPath !== expected) throw new Error('Missing exact output path');
            answer = 'command output verified';
          }
        }
        stream(response, { content: answer }, 'stop');
      } else {
        const name = 'host_workspace_media_command';
        if (!tools?.some(entry => entry.function?.name === name)) throw new Error('Missing workspace media command');
        const program = probeCommand ? 'ffprobe' : 'ffmpeg';
        const args = timestampedFrame ? ['-i', 'colors.mp4', '-ss', '0.301', '-vf', 'scale=16:24', '-an', '-frames:v', '1',
          denyCommand ? 'media-results/denied-timestamped.png' : 'media-results/approved-timestamped.png'] :
          concat ? ['-concat', '-i', 'red clip.mp4', '-i', 'blue clip.mp4', '-c', 'copy',
          `media-results/${denyCommand ? 'denied' : 'approved'}-concat.mp4`] :
          probeCommand ? ['-show_format', '-show_streams', '-of', 'json', 'fixture.mp4'] : videoCadence ?
          ['-i', 'video-window.mov', '-ss', '1.050', '-t', '0.400', '-vf', 'transpose=clock,scale=40:64', '-r', '25',
            '-c:v', 'mpeg4', '-c:a', 'aac', `media-results/${denyCommand ? 'denied' : 'approved'}-cadence.mp4`] : videoPad ?
          ['-i', 'filter-pattern.mp4', '-vf', 'pad=160:112:16:8:0x20A060', '-an', '-frames:v', '1',
            `media-results/${denyCommand ? 'denied' : 'approved'}-pad.png`] : videoWindow ?
          ['-i', 'video-window.mov', '-ss', '1.050', '-t', '0.400', '-vf', 'transpose=clock,scale=40:64', '-c:v', 'mpeg4', '-c:a', 'aac',
            `media-results/${denyCommand ? 'denied' : 'approved'}-window.mp4`] : audioEdit ?
          ['-i', 'fixture.mp4', '-ss', '0.125', '-t', '0.250', '-af', 'volume=-6.020dB', '-vn', '-ac', '1', '-ar', '16000',
            '-c:a', 'pcm_s16le', `media-results/${denyCommand ? 'denied' : 'approved'}-edit.wav`] : audioTrack ?
          ['-i', 'audio-tracks.mov', '-map', '0:a:1', '-ss', '0.115', '-t', '0.205', '-vn', '-ac', '2', '-ar', '44100',
            '-c:a', 'pcm_s16le', `media-results/${denyCommand ? 'denied' : 'approved'}-track.wav`] :
          ['-i', 'fixture.mp4', '-an', '-frames:v', '1', '-vf', 'scale=160:90',
            `media-results/${denyCommand ? 'denied' : 'approved'}-command.png`];
        stream(response, { tool_calls: [{ index: 0, id: 'media-command', type: 'function',
          function: { name, arguments: JSON.stringify({ program, arguments: args }) },
        }] }, 'tool_calls');
      }
      return;
    }
    if (last?.role === 'tool') {
      const value = JSON.stringify(last.content);
      if (isUnselected) {
        if (!value.includes('workspace media file')) throw new Error('Unselected media request was not rejected');
        stream(response, { content: 'media selection enforced' }, 'stop');
      } else if (isFrame) {
        if (!/media-results\/[A-F0-9-]+\.png/.test(value)) throw new Error('No workspace PNG from FFmpeg');
        stream(response, { content: 'media frame exported' }, 'stop');
      } else if (isVideo || isEncodedAudio) {
        if (!/media-results\/[A-F0-9-]+\.mp4/.test(value)) throw new Error('No workspace MP4 from FFmpeg');
        stream(response, { content: isEncodedAudio ? 'media audio encoded' : 'media video transcoded' }, 'stop');
      } else {
        if (value.includes('h264') !== isProbe) throw new Error('Unexpected approved/denied FFmpeg output');
        stream(response, { content: isProbe ? 'media metadata verified' : 'media denial verified' }, 'stop');
      }
      return;
    }

    if (!tools?.some(entry => entry.function?.name === 'host_workspace_media')) throw new Error('Missing workspace media tool');
    stream(response, { tool_calls: [{
      index: 0, id: 'media-call', type: 'function',
      function: { name: 'host_workspace_media', arguments: JSON.stringify({
        path: isUnselected ? 'unselected.mp4' : isVideo ? 'delayed-aac.mp4' : isEncodedAudio ? 'delayed-pcm.mov' : 'fixture.mp4',
        operation: isFrame ? 'firstFrame' : isVideo || isEncodedAudio ? 'transcodeMPEG4' : 'probe',
        ...(isVideo && { preserveAAC: true }),
        ...(isEncodedAudio && { audioMode: 'encodeAAC' }),
      }) },
    }] }, 'tool_calls');
  } catch (error) {
    console.error(error.message);
    response.writeHead(500).end();
  }
});

server.listen(0, '127.0.0.1');
await once(server, 'listening');
await writeFile(process.argv[2], String(server.address().port));
