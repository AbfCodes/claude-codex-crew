// File tools for local workers (MCP over stdio). Codex's own patch tool needs a call format that
// Ollama cannot send, so local models get plain search-and-replace instead. Codex runs this
// server outside its sandbox, so every path is checked here against the job folder.
// Known limit: another process that swaps a folder for a link between the check and the write.
import { chmodSync, existsSync, mkdirSync, readFileSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { dirname, isAbsolute, join, relative, resolve, sep } from 'node:path';
import { createInterface } from 'node:readline';

const root = realpathSync.native(process.argv[2]);

function target(path) {
  if (typeof path !== 'string' || !path || path.includes('\0')) throw new Error('path is required');
  if (isAbsolute(path) || /^[a-z]:/i.test(path)) throw new Error('use a path relative to the job folder');
  // Windows opens "name.", "name " and "name:stream" as "name", so refuse those spellings.
  if (path.split(/[\\/]/).some(part => !/^\.{1,2}$/.test(part) && /[. ]$|:/.test(part))) throw new Error('path is not allowed');
  const full = resolve(root, path);
  // Resolve links and short names on the nearest folder that exists, so neither can lead outside.
  let parent = full;
  while (!existsSync(parent)) {
    if (dirname(parent) === parent) throw new Error('path is outside the job folder');
    parent = dirname(parent);
  }
  const real = join(realpathSync.native(parent), relative(parent, full));
  const inside = relative(root, real);
  if (!inside || isAbsolute(inside) || inside.split(sep)[0] === '..') throw new Error('path is outside the job folder');
  if (inside.split(sep).some(part => /^(\.git|git~\d+)$/i.test(part))) throw new Error('path is not allowed');
  return real;
}

function readText(file) {
  const info = statSync(file);
  if (!info.isFile()) throw new Error('not a regular file');
  if (info.nlink > 1) throw new Error('the file is hard-linked and may be shared outside the job folder');
  return new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(readFileSync(file));
}

// Write beside the original and swap, so a failed write never leaves half a file.
function replaceFile(file, text) {
  const pending = `${file}.crew-${process.pid}.tmp`;
  try {
    writeFileSync(pending, text, { flag: 'wx' });
    chmodSync(pending, statSync(file).mode);
    renameSync(pending, file);
  } finally { rmSync(pending, { force: true }); }
}

function replaceOnce(text, before, after) {
  // Match with LF endings, then map the match back so lines outside the edit keep theirs.
  const flat = text.replace(/\r\n/g, '\n');
  const find = before.replace(/\r\n/g, '\n');
  const at = flat.indexOf(find);
  if (at < 0) throw new Error('old_text was not found; read the file again and copy the exact text');
  if (flat.indexOf(find, at + 1) >= 0) throw new Error('old_text was found more than once; include more nearby lines');
  const offset = position => {
    let original = 0;
    for (let i = 0; i < position; i++) original += text.startsWith('\r\n', original) ? 2 : 1;
    return original;
  };
  const start = offset(at), end = offset(at + find.length);
  const matched = text.slice(start, end);
  const crlf = (matched.includes('\n') ? matched : text).includes('\r\n');
  const put = after.replace(/\r\n/g, '\n');
  return text.slice(0, start) + (crlf ? put.replace(/\n/g, '\r\n') : put) + text.slice(end);
}

const tools = {
  read_file: {
    description: 'Read a text file, up to 300 lines at a time. Use start_line to read further.',
    fields: { path: 'File path relative to the job folder' },
    optional: { start_line: { type: 'integer', description: 'First line to read, from 1' } },
    run({ path, start_line: start = 1 }) {
      const lines = readText(target(path)).split(/\r?\n/);
      const from = Math.max(1, Number(start) || 1);
      const part = lines.slice(from - 1, from + 299);
      const end = from - 1 + part.length;
      return part.join('\n') + (end < lines.length ? `\n[lines ${from}-${end} of ${lines.length}; continue with start_line ${end + 1}]` : '');
    },
  },
  edit_file: {
    description: 'Change part of an existing file. old_text must match the file exactly, including indentation, and occur only once; include nearby lines to make it unique.',
    fields: { path: 'File path relative to the job folder', old_text: 'Exact text to replace', new_text: 'Text to put in its place' },
    run({ path, old_text: before, new_text: after }) {
      if (!before || typeof before !== 'string' || typeof after !== 'string') throw new Error('old_text and new_text are required');
      const file = target(path);
      replaceFile(file, replaceOnce(readText(file), before, after));
      return `Edited ${path}`;
    },
  },
  create_file: {
    description: 'Create a new file. Fails if the file already exists; use edit_file to change it.',
    fields: { path: 'File path relative to the job folder', content: 'Full text of the file' },
    run({ path, content }) {
      if (typeof content !== 'string') throw new Error('content is required');
      const file = target(path);
      mkdirSync(dirname(file), { recursive: true });
      writeFileSync(file, content, { flag: 'wx' });
      return `Created ${path}`;
    },
  },
};

function answer({ method, params }) {
  if (method === 'initialize') return { protocolVersion: params.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: 'crew-edit', version: '1.0.0' } };
  if (method === 'ping') return {};
  if (method === 'tools/list') {
    return { tools: Object.entries(tools).map(([name, tool]) => ({
      name, description: tool.description,
      inputSchema: { type: 'object', properties: { ...Object.fromEntries(Object.entries(tool.fields).map(([key, description]) => [key, { type: 'string', description }])), ...tool.optional }, required: Object.keys(tool.fields) },
    })) };
  }
  if (method === 'tools/call' && Object.hasOwn(tools, params?.name)) {
    try { return { content: [{ type: 'text', text: tools[params.name].run(params.arguments ?? {}) }] }; }
    catch (error) { return { isError: true, content: [{ type: 'text', text: `Error: ${error.message}` }] }; }
  }
  return null;
}

createInterface({ input: process.stdin }).on('line', line => {
  let message;
  try { message = JSON.parse(line); } catch { return; }
  if (message?.id === undefined) return;
  const result = answer(message);
  const reply = result ? { result } : { error: { code: -32601, message: 'Unknown method or tool' } };
  process.stdout.write(`${JSON.stringify({ jsonrpc: '2.0', id: message.id, ...reply })}\n`);
});
