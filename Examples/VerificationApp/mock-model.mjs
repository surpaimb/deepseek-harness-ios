// Deterministic Anthropic Messages endpoint for the Apple Silicon simulator.
import { randomUUID } from 'node:crypto';
import { createServer } from 'node:http';
import { createRequire } from 'node:module';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { createSkillCatalogFixture } from './mock-skill-catalog.mjs';

const key = 'dsh-simulator-fixture';
const alarmFixtures = new Map();
const photoAlbumFixtures = new Map();
let sawUnexpectedImagePrompt = false;

function checkCanvasReferences(content, separate) {
  const images = content.filter(block => block?.type === 'image');
  if (images.length !== (separate ? 2 : 1)) return false;
  const pngPackage = process.env.DSH_CANVAS_FIXTURE_PNG_PACKAGE ?? './Engine/node_modules/pngjs';
  const { PNG } = createRequire(import.meta.url)(pngPackage);
  const decoded = images.map(block => PNG.sync.read(Buffer.from(block.source.data, 'base64')));
  const matches = (image, x, y, color) => {
    const offset = 4 * (Math.floor(y * image.height) * image.width + Math.floor(x * image.width));
    return image.data.subarray(offset, offset + 4).equals(Buffer.from(color));
  };
  const red = [255, 0, 0, 255], purple = [255, 0, 255, 255];
  if (separate) return matches(decoded[0], 0.5, 0.5, red) && matches(decoded[1], 0.5, 0.5, purple);
  return matches(decoded[0], 0.25, 0.25, red) && matches(decoded[0], 0.25, 0.75, purple) &&
    matches(decoded[0], 0.75, 0.25, [0, 0, 0, 0]);
}

function frame(response, value) {
  response.write(`event: ${value.type}\ndata: ${JSON.stringify(value)}\n\n`);
}

async function stream(response, model, messages, tools) {
  const blocks = content => Array.isArray(content) ? content : typeof content === 'string' ? [{ type: 'text', text: content }] : [];
  const isPromptText = block => block?.type === 'text' && typeof block.text === 'string' && !block.text.startsWith('<system-reminder>');
  const latest = messages.findLastIndex(message => message.role === 'user' &&
    blocks(message.content).some(block => isPromptText(block) || block?.type === 'image' || block?.type === 'tool_result'));
  const content = blocks(messages[latest]?.content);
  const previousTool = content.find(block => block?.type === 'tool_result');
  const prompt = content.filter(isPromptText).map(block => block.text).join(' ');
  const isImage = block => block?.type === 'image' && block.source?.type === 'base64' &&
    /^image\/(png|jpeg)$/.test(block.source.media_type) && block.source.data?.length > 32;
  const canvasPrompt = content.find(block => block?.type === 'text' &&
    /^Verify canvas (composed reference|separate references)$/.test(block.text?.trim() ?? ''));
  if (!canvasPrompt && content.some(isImage)) sawUnexpectedImagePrompt = true;
  const localScript = /^local-js-(run|disabled) (fixture_[a-f0-9]{8}) (alpha|beta|catalogv2)$/.exec(prompt);
  const alarmFixture = /^workspace-alarm-(create|list|cancel) ([a-f0-9]{8})$/.exec(prompt);
  const photoFixture = /^photo-album-(absent|create|delete) ([a-f0-9]{8})$/.exec(prompt);

  let tool;
  const browserAction = /^Verify DSH browser (fill|press) ([0-9a-f-]{36})$/i.exec(prompt);
  const pageScroll = /^Verify DSH browser scroll ([0-9a-f-]{36})(?: (up|down|left|right))?$/i.exec(prompt);
  const regionScroll = /^Verify DSH browser region ([0-9a-f-]{36}) ([a-z-]+) (up|down|left|right)$/i.exec(prompt);
  const browserSelection = /^Verify DSH browser select ([0-9a-f-]{36}) (\d+)$/i.exec(prompt);
  const downloadAction = /^Verify DSH browser download ([0-9a-f-]{36}) (\d+)$/i.exec(prompt);
  if (!previousTool && prompt === 'Verify DSH browser read') {
    tool = { name: 'host_browser_read', input: {} };
  } else if (!previousTool && pageScroll) {
    tool = { name: 'host_browser_scroll', input: { snapshot_id: pageScroll[1], direction: pageScroll[2] ?? 'down' } };
  } else if (!previousTool && regionScroll) {
    tool = { name: 'host_browser_scroll_region', input: { snapshot_id: regionScroll[1], region_id: regionScroll[2], direction: regionScroll[3] } };
  } else if (!previousTool && downloadAction) {
    tool = { name: 'host_browser_download', input: { snapshot_id: downloadAction[1], link_id: Number(downloadAction[2]) } };
  } else if (!previousTool && browserSelection) {
    tool = { name: 'host_browser_select', input: { snapshot_id: browserSelection[1], element_id: 'delivery', option_id: Number(browserSelection[2]) } };
  } else if (!previousTool && browserAction) {
    const snapshot_id = browserAction[2];
    switch (browserAction[1]) {
      case 'fill': tool = { name: 'host_browser_fill', input: { snapshot_id, element_id: 'entry', text: '已确认 👋' } }; break;
      case 'press': tool = { name: 'host_browser_press', input: { snapshot_id, element_id: 'reveal' } }; break;
    }
  } else if (!previousTool && prompt === 'Write unapproved.txt') {
    tool = { name: 'write', input: { file_path: 'unapproved.txt', content: 'This write needs approval.' } };
  } else if (!previousTool && prompt === 'Load the bundled overview skill') {
    tool = { name: 'skill', input: { name: 'workspace-overview' } };
  } else if (!previousTool && prompt === 'Run the bundled overview tool') {
    tool = { name: 'workspace_overview', input: {} };
  } else if (!previousTool && prompt === 'Run the bundled MCP text tool') {
    tool = { name: 'mcp__fixture__count_text', input: { text: 'hello 世界\nhi' } };
  } else if (!previousTool && prompt === 'Verify workspace image tool') {
    tool = { name: 'read_image', input: { file_path: 'verification.png' } };
  } else if (!previousTool && prompt === 'Verify bundled Node conversion') {
    tool = { name: 'bash', input: { command: "printf '%s\\n' 'title: 真机模拟' | node yaml-to-json" } };
  } else if (!previousTool && prompt === 'Verify workspace Git fast-forward') {
    tool = { name: 'bash', input: { command: 'git merge --ff-only review/simulator' } };
  } else if (!previousTool && prompt.includes('host_workspace_file_count')) {
    tool = { name: 'host_workspace_file_count', input: {} };
  } else if (!previousTool && prompt.includes('welcome.txt')) {
    tool = { name: 'read_workspace_text', input: { path: 'welcome.txt' } };
  }
  if (localScript?.[1] === 'run') {
    const name = `host_javascript_plugin_${localScript[2]}`;
    if (!tools.some(entry => entry.name === name)) throw new Error('The enabled local JavaScript tool was not advertised.');
    tool = { name, input: { stdin: `  local-js-proof-${localScript[3]}  ` } };
  }
  if (alarmFixture) {
    const [, action, tag] = alarmFixture;
    const title = `DSH Weekly ${tag}`;
    const id = alarmFixtures.get(title);
    if (!tools.some(entry => entry.name === 'host_workspace_alarms')) throw new Error('The AlarmKit fixture tool was not advertised.');
    const input = action === 'create' ? { action, title, hour: 7, minute: 45, weekdays: ['tuesday', 'thursday'] }
      : action === 'cancel' ? { action, id, title }
      : { action };
    tool = { name: 'host_workspace_alarms', input };
  }
  if (!previousTool && photoFixture) {
    const [, action, tag] = photoFixture;
    const title = `DSH Photos ${tag}`;
    if (action === 'create') tool = { name: 'host_photo_album_create', input: { title } };
    if (action === 'delete') {
      tool = { name: 'host_photo_album_edit', input: {
        action: 'delete', album_id: photoAlbumFixtures.get(tag),
      } };
    }
  }
  if (tool && !tools.some(entry => entry.name === tool.name)) tool = undefined;

  response.writeHead(200, { 'Content-Type': 'text/event-stream' });
  frame(response, { type: 'message_start', message: {
    id: randomUUID(), type: 'message', role: 'assistant', content: [], model, stop_reason: null,
    stop_sequence: null, usage: { input_tokens: 12, output_tokens: 0 },
  } });
  frame(response, { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } });
  let chunks = ['设备测试', '答复已完成。'];
  if (tool) chunks = ['正在等待', '本机工具审批。'];
  if (previousTool) {
    const output = typeof previousTool.content === 'string'
      ? previousTool.content : previousTool.content?.map(block => block.text).join(' ');
    chunks = Array.isArray(previousTool.content) && previousTool.content.some(isImage)
      ? ['Workspace image received'] : ['工具调用已返回。', output ?? ''];
    const relatedCall = messages.slice(0, latest).reverse().flatMap(message => blocks(message.content))
      .find(block => block?.type === 'tool_use' && block.id === previousTool.tool_use_id);
    if (relatedCall?.name?.startsWith('host_javascript_plugin_fixture_')) {
      if (previousTool.is_error) {
        chunks = ['Local JavaScript was denied'];
      } else {
        const result = JSON.parse(output);
        const input = relatedCall.input.stdin.trim();
        const expected = input.endsWith('-catalogv2') ? input.toUpperCase() : input;
        chunks = result.status === 'completed' && result.stdout.trim() === expected ? [`Script returned ${expected}`] : ['Unexpected script output'];
      }
    }
    if (relatedCall?.name === 'host_workspace_alarms') {
      if (previousTool.is_error) {
        chunks = [output?.includes('Enable workspace alarms') ? 'Alarm authorization required' : 'Alarm request denied'];
      } else {
        const result = JSON.parse(output);
        if (relatedCall.input.action === 'create') {
          const input = relatedCall.input;
          if (result.title === input.title && result.hour === 7 && result.minute === 45 &&
              JSON.stringify(result.weekdays) === JSON.stringify(input.weekdays) && /^[a-f0-9-]{36}$/.test(result.id)) {
            alarmFixtures.set(result.title, result.id);
            chunks = [`Alarm scheduled ${result.title}`];
          } else { chunks = ['Unexpected alarm schedule']; }
        } else if (relatedCall.input.action === 'list') {
          const marker = messages.slice(0, latest).reverse().flatMap(message => blocks(message.content))
            .find(block => block?.type === 'text' && /^workspace-alarm-list [a-f0-9]{8}$/.test(block.text));
          const tag = marker?.text.split(' ').at(-1);
          const weekly = result.alarms?.find(alarm => alarm.title === `DSH Weekly ${tag}`);
          const once = result.alarms?.find(alarm => alarm.title === `DSH Once ${tag}`);
          chunks = weekly?.id && weekly.id === alarmFixtures.get(weekly.title) && once?.at ? ['Alarm list restored'] : ['Alarm list mismatch'];
        } else {
          chunks = result.canceled && result.id === relatedCall.input.id ? ['Alarm canceled'] : ['Alarm cancellation mismatch'];
        }
      }
    }
    if (relatedCall?.name === 'host_photo_album_create') {
      if (previousTool.is_error) {
        chunks = [output?.includes('declined') ? 'Photos confirmation declined' : 'Photos create failed'];
      } else {
        const { album } = JSON.parse(output);
        const title = relatedCall.input.title;
        const tag = /^DSH Photos ([a-f0-9]{8})$/.exec(title)?.[1];
        if (tag && album.title === title && /^[\da-f-]{36}$/i.test(album.id)) {
          photoAlbumFixtures.set(tag, album.id);
          chunks = ['Synthetic Photos album created'];
        } else { chunks = ['Unexpected Photos result']; }
      }
    }
    if (relatedCall?.name === 'host_photo_album_edit') {
      chunks = !previousTool.is_error && JSON.parse(output).updated ? ['Synthetic Photos album deleted'] : ['Photos deletion failed'];
    }
  }
  if (photoFixture?.[1] === 'absent') {
    const advertised = tools.some(entry => entry.name.startsWith('host_photo_'));
    chunks = [advertised ? 'Photos was unexpectedly exposed' : `Photos unavailable ${photoFixture[2]}`];
  }
  if (localScript?.[1] === 'disabled') {
    const name = `host_javascript_plugin_${localScript[2]}`;
    chunks = tools.some(entry => entry.name === name) ? ['Disabled script was advertised'] : ['Disabled script is absent'];
  }
  if (prompt.includes('Verify selected image payload')) {
    chunks = content.some(isImage) ? ['Selected image received'] : ['Selected image missing'];
  }
  if (canvasPrompt) {
    const separate = canvasPrompt.text.trim().endsWith('separate references');
    let verified = false;
    try { verified = !sawUnexpectedImagePrompt && checkCanvasReferences(content, separate); }
    catch { /* Invalid or unexpected image blocks. */ }
    chunks = [verified ? (separate ? 'Two separate canvas references verified' : 'Composite canvas reference verified')
      : 'Unexpected canvas references'];
  }
  if (prompt === 'Verify image history after restart') {
    chunks = messages.slice(0, latest).some(message => blocks(message.content).some(isImage))
      ? ['Saved image received'] : ['Saved image missing'];
  }
  if (prompt === 'Verify saved simulator smoke context') {
    const saved = /dsh-simulator-marker-[a-f0-9-]{36}/.exec(JSON.stringify(messages.slice(0, -1)));
    chunks = saved ? ['Restored: ', saved[0]] : ['The previous tool result is missing.'];
  }
  if (prompt === 'Verify imported DeepSeek history') {
    const saved = JSON.stringify(messages.slice(0, -1)).includes('dsh-history-harborclock');
    chunks = saved ? ['Imported context: ', 'dsh-history-harborclock'] : ['The imported context is missing.'];
  }
  if (prompt === 'Verify DeepSeek branch context') {
    const previous = JSON.stringify(messages.slice(0, latest));
    const matching = ['current', 'selected', 'unselected'].filter(branch => previous.includes(`dsh-branch-proof-${branch}`));
    chunks = matching.length === 1 ? [`Restored DeepSeek branch: ${matching[0]}`] : ['Unexpected DeepSeek branch context'];
  }
  if (prompt.includes('https://example.invalid/verification-share-')) {
    chunks = [prompt.includes('DirectShareFixture') ? 'Share direct edited reply' : 'Share fixture reply'];
  }
  if (prompt.startsWith('You are the selected member of a locally hosted DSH group.')) {
    const group = JSON.parse(prompt.slice(prompt.indexOf('{')));
    if (typeof group.message === 'string' && group.message.includes('https://example.invalid/verification-share-')) {
      chunks = [`Share group reply for ${group.selectedMember}`];
    }
    if (group.message === 'ordered-group-fixture') {
      const shared = group.recentTurns.some(turn => turn.reply === 'Ordered Reviewer reply');
      if (group.selectedMember === 'Reviewer') chunks = ['Ordered Reviewer reply'];
      if (group.selectedMember === 'Planner') chunks = [shared ? 'Planner received Reviewer reply' : 'Reviewer reply missing'];
    }
  }
  for (const text of chunks) {
    if (response.destroyed) return;
    frame(response, { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text } });
    await delay(180);
  }
  frame(response, { type: 'content_block_stop', index: 0 });
  if (tool) {
    frame(response, { type: 'content_block_start', index: 1,
      content_block: { type: 'tool_use', id: `local-${randomUUID()}`, name: tool.name, input: {} } });
    frame(response, { type: 'content_block_delta', index: 1,
      delta: { type: 'input_json_delta', partial_json: JSON.stringify(tool.input) } });
    frame(response, { type: 'content_block_stop', index: 1 });
  }
  frame(response, { type: 'message_delta', delta: { stop_reason: tool ? 'tool_use' : 'end_turn', stop_sequence: null },
    usage: { output_tokens: 8 } });
  frame(response, { type: 'message_stop' });
  response.end();
}

const transferRequests = { file: 0, redirect: 0, oversized: 0 };
const sessionRequests = { signIn: 0, authorized: 0, denied: 0, redirected: 0, oversized: 0, unbounded: 0 };
const sessionCookie = 'dsh_browser_session=synthetic';

async function handle(request, response) {
  if (request.method === 'GET' && request.url === '/browser-session-signin') {
    response.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' }).end(`<!doctype html>
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <form method="post" action="/browser-session-signin">
      <input type="hidden" name="fixture" value="sign-in"><button type="submit">Sign in to fixture</button>
      </form>`);
    return;
  }
  if (request.method === 'POST' && request.url === '/browser-session-signin') {
    let form = '';
    for await (const bytes of request) {
      if (form.length + bytes.length > 256) { response.writeHead(413).end(); return; }
      form += bytes.toString('utf8');
    }
    if (form !== 'fixture=sign-in') { response.writeHead(400).end(); return; }
    sessionRequests.signIn++;
    response.writeHead(303, { Location: '/browser-session-files', 'Cache-Control': 'no-store',
      'Set-Cookie': `${sessionCookie}; Path=/; HttpOnly; SameSite=Strict` }).end();
    return;
  }
  if (request.method === 'GET' && request.url === '/browser-session-counts') {
    response.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify(sessionRequests));
    return;
  }
  if (request.method === 'GET' && request.url?.startsWith('/browser-session-')) {
    const authorized = request.headers.cookie?.split(';').some(value => value.trim() === sessionCookie);
    if (request.url === '/browser-session-files') {
      response.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store' }).end(`<!doctype html>
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <p>${authorized ? 'Browser session active' : 'Browser session missing'}</p>
        <p><a download="session.txt" href="/browser-session-resource">Session resource</a></p>
        <p><a download="redirect.txt" href="/browser-session-redirect">Redirect fixture</a></p>
        <p><a download="oversized.dat" href="/browser-session-large">Oversized fixture</a></p>
        <p><a download="unknown-size.dat" href="/browser-session-unknown">Unbounded fixture</a></p>`);
      return;
    }
    if (request.url === '/browser-session-resource') {
      if (authorized) sessionRequests.authorized++;
      else sessionRequests.denied++;
    }
    if (request.url === '/browser-session-fallback') sessionRequests.redirected++;
    if (!authorized) { response.writeHead(401, { 'Content-Length': 0 }).end(); return; }
    if (request.url === '/browser-session-redirect') {
      response.writeHead(302, { Location: '/browser-session-fallback', 'Cache-Control': 'no-store', 'Content-Length': 0 }).end();
      return;
    }
    if (request.url === '/browser-session-large') {
      sessionRequests.oversized++;
      const size = 17 * 1024 * 1024;
      const piece = Buffer.alloc(256 * 1024);
      response.writeHead(200, { 'Content-Type': 'application/octet-stream', 'Content-Length': size,
        'Content-Disposition': 'attachment; filename="oversized.dat"', 'Cache-Control': 'no-store' });
      for (let sent = 0; sent < size && !response.destroyed; sent += piece.length) {
        response.write(piece);
        await delay(60);
      }
      if (!response.destroyed) response.end();
      return;
    }
    if (request.url === '/browser-session-unknown') {
      sessionRequests.unbounded++;
      response.writeHead(200, { 'Content-Type': 'application/octet-stream', 'Transfer-Encoding': 'chunked' });
      response.write('Size unavailable');
      response.end();
      return;
    }
    const payload = 'Exact browser-session resource';
    response.writeHead(200, { 'Content-Type': 'text/plain', 'Content-Length': Buffer.byteLength(payload),
      'Content-Disposition': 'attachment; filename="session.txt"', 'Cache-Control': 'no-store' }).end(payload);
    return;
  }
  if (request.method === 'GET' && request.url === '/browser-upload-ui') {
    response.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' }).end(`<!doctype html>
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <style>body { font: 16px system-ui; margin: 12px; } input { display: block; margin-top: 14px; height: 42px; }</style>
      <form action="/browser-upload-ui" method="post" enctype="multipart/form-data">
      <label for="document">Fixture document</label><input name="document" id="document" type="file">
      <p id="file-state">No file selected</p><button type="submit">Send fixture file</button></form>
      <script>document.querySelector('input').onchange = event => {
        document.querySelector('#file-state').textContent = 'Selected ' + event.target.files[0].name;
      };</script>`);
    return;
  }
  if (request.method === 'POST' && request.url === '/browser-upload-ui') {
    let body = '';
    for await (const data of request) {
      if (body.length + data.length > 4_096) { response.writeHead(413).end(); return; }
      body += data.toString('utf8');
    }
    const match = /name="document"; filename="selected\.txt"\r\n[^\r\n]+\r\n\r\nExact selected fixture payload\r\n/.test(body);
    const result = match ? 'Exact fixture upload received' : 'Rejected fixture file';
    response.writeHead(match ? 200 : 400, { 'Content-Type': 'text/html; charset=utf-8' }).end(`<p>${result}</p>`);
    return;
  }
  if (request.method === 'GET' && request.url === '/browser-download-log') {
    response.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify(transferRequests));
    return;
  }
  if (request.method === 'GET' && request.url === '/browser-file?download-private-token') {
    transferRequests.file++;
    response.writeHead(200, { 'Content-Type': 'text/plain', 'Content-Disposition': 'attachment; filename="fixture.txt"' });
    response.end('WebKit reviewed file bytes 👋\n');
    return;
  }
  if (request.method === 'GET' && request.url === '/browser-redirect-file') {
    transferRequests.redirect++;
    response.writeHead(302, { Location: '/browser-file?download-private-token' }).end();
    return;
  }
  if (request.method === 'GET' && request.url === '/browser-oversized-file') {
    transferRequests.oversized++;
    response.writeHead(200, { 'Content-Type': 'application/octet-stream', 'Content-Length': 17 * 1024 * 1024 });
    response.write(Buffer.from([0]));
    await delay(350);
    response.end();
    return;
  }
  if (request.method === 'GET' && request.url?.split('?')[0] === '/browser-tool-fixture') {
    response.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' }).end(`<!doctype html>
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>Fixture browser page</title>
      <style>
        body, input, button { font-family: system-ui; }
        h2 { font-size: 1rem; } #result { min-height: 1.5rem; }
        footer { margin-top: 110vh; width: 1800px; }
        #delivery-panel, #hidden-panel, #clipped-panel { width: 240px; height: 76px; overflow: auto; }
        .wide-content { width: 1200px; height: 360px; }
        .clip-shell { position: relative; width: 44px; height: 2px; overflow: hidden; }
        #clipped-panel { position: absolute; left: 180px; }
      </style>
      <main><h2>Fixture browser page</h2>
      <a href="/signed-resource?fixture-link-token#fixture-link-fragment">Fixture report</a>
      <label for="entry">Approved text</label><input id="entry" value="entry-value-token">
      <input type="password" id="password" value="not-for-model">
      <button type="submit" id="submit">Submit</button>
      <button type="button" id="hidden" hidden>Hidden button</button>
      <button type="button" id="reveal">Reveal entered text</button><p id="result"></p>
      <label for="delivery">Delivery speed</label><select id="delivery">
        <option value="first-option-private-token">Standard</option>
        <option value="hidden-option-private-token" hidden>Hidden option</option>
        <optgroup label="Unavailable" disabled><option>Disabled group option</option></optgroup>
        <option value="second-option-private-token">加急</option>
        <option value="duplicate-option-private-token">加急</option>
        <option style="display: none">Filtered option</option>
      </select><p id="delivery-result">Selection unchanged</p>
      <select id="multi-delivery" multiple><option>Multiple selection</option></select>
      <div id="delivery-panel" aria-label="Delivery history"><div class="wide-content">Delivery history entries</div></div>
      <div id="hidden-panel" hidden><div class="wide-content">Hidden panel</div></div>
      <div class="clip-shell"><div id="clipped-panel"><div class="wide-content">Clipped panel</div></div></div>
      <span hidden>hidden-outline-token</span><span contenteditable>editor-value-token</span>
      <p><a download="fixture.txt" href="/browser-file?download-private-token">Fixture download</a>
      <a download="redirect.txt" href="/browser-redirect-file">Redirect fixture</a>
      <a download="oversized.dat" href="/browser-oversized-file">Oversized fixture</a>
      <a download="outside.txt" href="https://example.invalid/document">Other origin</a>
      <a download="hidden.txt" href="/browser-file?download-private-token" hidden>Hidden file</a></p>
      </main><footer>Last page section</footer>
      <script>
        document.getElementById('reveal').addEventListener('click', () => {
          document.getElementById('result').textContent = document.getElementById('entry').value;
        });
        const delivery = document.getElementById('delivery');
        let inputCount = 0;
        let changeCount = 0;
        delivery.addEventListener('input', () => { inputCount++; });
        delivery.addEventListener('change', () => {
          changeCount++;
          document.getElementById('delivery-result').textContent =
            'Selected index ' + delivery.selectedIndex + ', input ' + inputCount + ', change ' + changeCount;
        });
      </script>`);
    return;
  }
  if (request.method !== 'POST' || request.url?.split('?')[0] !== '/v1/messages' || request.headers['x-api-key'] !== key) {
    response.writeHead(404).end();
    return;
  }
  try {
    const chunks = [];
    let size = 0;
    for await (const chunk of request) {
      size += chunk.length;
      if (size > 1024 * 1024) {
        response.writeHead(413).end();
        return;
      }
      chunks.push(chunk);
    }
    const { model, messages, tools = [] } = JSON.parse(Buffer.concat(chunks));
    await stream(response, model, messages, tools);
  } catch (error) {
    if (process.env.DSH_MODEL_FIXTURE_DIAGNOSTICS === '1') console.error(error.name, error.message);
    if (!response.headersSent) response.writeHead(400);
    response.end();
  }
}

export function startFixture(port, catalogKeyFile) {
  const catalog = catalogKeyFile ? createSkillCatalogFixture(catalogKeyFile) : undefined;
  return createServer((request, response) => {
    if (!catalog?.(request, response)) return handle(request, response);
  }).listen(port, '127.0.0.1');
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const port = Number(process.argv[2] ?? 41727);
  if (!Number.isInteger(port) || (port !== 0 && port < 1024) || port > 65535) {
    throw new Error('Invalid simulator fixture port');
  }
  const server = startFixture(port, process.argv[3]);
  server.once('listening', () => {
    console.log(`Simulator model endpoint: http://127.0.0.1:${server.address().port}`);
    console.log(`Fixture API key: ${key}`);
  });
}
