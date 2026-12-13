// File tools for local workers (MCP over stdio). Codex's own patch tool needs a call format that
// Ollama cannot send, so local models get plain search-and-replace instead. Codex runs this
// server outside its sandbox, so every path is checked here against the job folder.
import { existsSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from 'node:fs';
import { dirname, isAbsolute, join, relative, resolve, sep } from 'node:path';
import { createInterface } from 'node:readline';

const root = realpathSync(process.argv[2]);

function target(path) {
  if (typeof path !== 'string' || !path || path.includes('\0')) throw new Error('path is required');
  const full = resolve(root, path);
  // Resolve links on the nearest folder that exists, so a link cannot lead outside the job.
  let parent = full;
  while (!existsSync(parent)) parent = dirname(parent);
  const real = join(realpathSync(parent), relative(parent, full));
  const inside = relative(root, real);
  if (!inside || isAbsolute(inside) || inside.split(sep)[0] === '..') throw new Error('path is outside the job folder');
  if (inside.split(sep).some(part => /^\.git$/i.test(part) || part.includes(':'))) throw new Error('path is not allowed');
  return real;
}

const readText = file => new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(readFileSync(file));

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
      const text = readText(file);
      const native = value => text.includes('\r\n') ? value.replace(/\r?\n/g, '\r\n') : value.replace(/\r\n/g, '\n');
      const count = text.split(native(before)).length - 1;
      if (count !== 1) throw new Error(`old_text was found ${count} times; read the file again and copy the exact text${count ? ' with more nearby lines' : ''}`);
      writeFileSync(file, text.replace(native(before), () => native(after)));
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
