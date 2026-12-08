const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');

const args = process.argv.slice(2);
if (args[0] === 'auth' && args[1] === 'status') {
  console.log(JSON.stringify({ loggedIn: true }));
} else if (args[0] === 'login' && args[1] === 'status') {
  console.log('Logged in using ChatGPT (stub)');
} else if (args[0] === '--version') {
  console.log('codex-cli stub');
} else {
  fs.appendFileSync(path.join(process.env.HOME, 'stub-args.log'), args.join('\n') + '\n');
  const index = args.slice(0, -1).lastIndexOf('-o');
  fs.readFileSync(0);
  setTimeout(() => {
    if (!args.includes('--oss') && fs.statSync(path.join(process.env.HOME, 'stub-limit'), { throwIfNoEntry: false })?.isFile()) {
      console.error("ERROR: You've hit your usage limit. Try again at 11:00 PM.");
      process.exitCode = 1;
      return;
    }
    if (process.env.STUB_WRITE_BOM) fs.writeFileSync(process.env.STUB_WRITE_BOM, '\uFEFFprint(2)\n');
    if (process.env.STUB_MOJIBAKE) fs.writeFileSync(process.env.STUB_MOJIBAKE, 'Â· â†’ Ã©\n');
    if (process.env.STUB_INVALID_UTF8) fs.writeFileSync(process.env.STUB_INVALID_UTF8, Buffer.from([0xC3, 0x28]));
    if (process.env.STUB_DELETE_LINES) fs.writeFileSync(process.env.STUB_DELETE_LINES, '# Keep\n');
    if (process.env.STUB_EXTRA) fs.writeFileSync(process.env.STUB_EXTRA, 'extra\n');
    if (process.env.STUB_SECRET) fs.writeFileSync(process.env.STUB_SECRET, 'OPENAI_API_KEY=sk-proj-Q9k2X7c4E6f8A3n5B0m1Z7d5R8t2L6s4U9w3H1j0\nENTROPY_SAMPLE=G7uQk6N9p2L4s1yV8b3Rz0Tf\n');
    if (process.env.STUB_BOM_FROM) {
      const file = process.env.STUB_BOM_FROM;
      fs.writeFileSync(file, Buffer.concat([Buffer.from('\uFEFF'), fs.readFileSync(file)]));
    }
    if (process.env.STUB_FORCE_ADD) execFileSync('git', ['--literal-pathspecs', 'add', '-f', '--', process.env.STUB_FORCE_ADD]);
    if (index >= 0 && args[index + 1]) {
      fs.writeFileSync(args[index + 1], '## Changed files\nnone\n## Verified\nstub run\n## Not verified\nnone\n## Questions\nnone\n');
    }
    console.log('tokens used');
    console.log('1,234');
  }, Number(process.env.STUB_SLEEP || 2) * 1000);
}
