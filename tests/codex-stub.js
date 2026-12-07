const fs = require('node:fs');
const path = require('node:path');

const args = process.argv.slice(2);
fs.appendFileSync(path.join(process.env.HOME, 'stub-args.log'), args.join('\n') + '\n');
if (args[0] === 'login') {
  console.log('Logged in using ChatGPT (stub)');
} else if (args[0] === '--version') {
  console.log('codex-cli stub');
} else {
  const index = args.slice(0, -1).lastIndexOf('-o');
  fs.readFileSync(0);
  setTimeout(() => {
    if (!args.includes('--oss') && fs.statSync(path.join(process.env.HOME, 'stub-limit'), { throwIfNoEntry: false })?.isFile()) {
      console.error("ERROR: You've hit your usage limit. Try again at 11:00 PM.");
      process.exitCode = 1;
      return;
    }
    if (process.env.STUB_WRITE_BOM) fs.writeFileSync(process.env.STUB_WRITE_BOM, '\uFEFFprint(2)\n');
    if (process.env.STUB_EXTRA) fs.writeFileSync(process.env.STUB_EXTRA, 'extra\n');
    if (index >= 0 && args[index + 1]) {
      fs.writeFileSync(args[index + 1], '## Changed files\nnone\n## Verified\nstub run\n## Not verified\nnone\n## Questions\nnone\n');
    }
    console.log('tokens used');
    console.log('1,234');
  }, Number(process.env.STUB_SLEEP || 2) * 1000);
}
