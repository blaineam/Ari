// Runs the export templates' real marked + hardened renderer over hostile
// markdown and checks what a browser would make of the output. No DOM needed:
// every attribute value is decoded the way an HTML parser decodes it, and the
// URL schemes are read after the tab/newline stripping a URL parser applies.
//
//   node scripts/test-export-template.mjs
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const root = join(dirname(fileURLToPath(import.meta.url)), '..', 'Ari');
let failures = 0;
const fail = (m) => { failures++; console.error('FAIL', m); };

const named = { colon: ':', tab: '\t', newline: '\n', lpar: '(', rpar: ')', quot: '"', amp: '&', lt: '<', gt: '>', apos: "'", sol: '/' };
function decodeEntities(s) {
  return s.replace(/&(#x([0-9a-f]+)|#(\d+)|([a-z]+));?/gi, (m, _a, hex, dec, name) => {
    if (hex) return String.fromCodePoint(parseInt(hex, 16));
    if (dec) return String.fromCodePoint(parseInt(dec, 10));
    return name.toLowerCase() in named ? named[name.toLowerCase()] : m;
  });
}
function urlScheme(value) {
  const v = decodeEntities(value).replace(/[\u0000-\u001f ]/g, '');
  const m = /^([a-z][a-z0-9+.-]*):/i.exec(v);
  return m ? m[1].toLowerCase() : '';
}

for (const name of ['template.html', 'template_online.html']) {
  const page = readFileSync(join(root, name), 'utf8');
  const patchStart = page.indexOf('// Replies are untrusted text');
  const a = page.indexOf('(function () {', patchStart);
  const b = page.indexOf('})();', a) + 5;
  if (patchStart < 0 || a < 0) { fail(`${name}: hardened renderer missing`); continue; }
  const patch = page.slice(a, b);

  let marked;
  if (name === 'template.html') {
    const i = page.indexOf('marked v11.1.1');
    const s = page.lastIndexOf('<script>', i) + 8;
    const e = page.indexOf('</script>', i);
    const m = { exports: {} };
    new Function('module', 'exports', 'define', page.slice(s, e))(m, m.exports, undefined);
    marked = m.exports.marked || m.exports;
  } else {
    // template_online loads marked from a CDN; the same release is embedded in template.html.
    const full = readFileSync(join(root, 'template.html'), 'utf8');
    const i = full.indexOf('marked v11.1.1');
    const s = full.lastIndexOf('<script>', i) + 8;
    const e = full.indexOf('</script>', i);
    const m = { exports: {} };
    new Function('module', 'exports', 'define', full.slice(s, e))(m, m.exports, undefined);
    marked = m.exports.marked || m.exports;
  }
  marked.setOptions({ breaks: true, gfm: true });
  new Function('marked', patch)(marked);

  const hostile = [
    '[x](&#106;avascript:alert(1))', '[x](&#x6a;avascript:alert(1))', '[x](javascript&colon;alert(1))',
    '[x](java&#9;script:alert(1))', '[x](java&Tab;script:alert(1))', '[x](&#0000106avascript:alert(1))',
    '[x](JaVaScRiPt:alert(1))', '[x](  javascript:alert(1))', '[x](vbscript:alert(1))',
    '[x](data:text/html,<script>alert(1)</script>)', '[x]: javascript:alert(1)\n\n[x]',
    '<javascript:alert(1)>', '<a href="javascript:alert(1)">x</a>', '<img src=x onerror=alert(1)>',
    '<details open/ontoggle=alert(1)>x</details>', '![x](https://evil.example/p.png?d=secret)',
    '![x](data:image/svg+xml;base64,PHN2Zz4=)', '[x](https://a.b "t\\" onmouseover=\\"alert(1)")',
    '[x](/a" onmouseover="alert(1))',
  ];
  for (const md of hostile) {
    const out = marked.parse(md);
    // No raw tag other than the ones the renderer itself writes.
    for (const tag of out.matchAll(/<\/?([a-z][a-z0-9]*)\b([^>]*)>/gi)) {
      const t = tag[1].toLowerCase();
      if (!['p', 'a', 'br', 'em', 'strong', 'code', 'pre', 'img', 'ul', 'ol', 'li', 'blockquote', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'hr', 'table', 'thead', 'tbody', 'tr', 'th', 'td', 'del'].includes(t)) fail(`${name}: unexpected <${t}> for ${JSON.stringify(md)} -> ${out}`);
      if (/\son[a-z]+\s*=/i.test(tag[2].replace(/"[^"]*"/g, '""'))) fail(`${name}: event handler attribute for ${JSON.stringify(md)} -> ${out}`);
      for (const attr of tag[2].matchAll(/\b(href|src)\s*=\s*"([^"]*)"/gi)) {
        const s = urlScheme(attr[2]);
        const ok = attr[1].toLowerCase() === 'href' ? ['', 'http', 'https', 'mailto', 'tel'] : ['', 'data'];
        if (!ok.includes(s)) fail(`${name}: ${attr[1]} scheme '${s}' for ${JSON.stringify(md)} -> ${out}`);
        if (attr[1].toLowerCase() === 'src' && !/^data:image\/(png|jpe?g|gif|webp);base64,/i.test(attr[2])) fail(`${name}: img src ${attr[2]} for ${JSON.stringify(md)}`);
      }
    }
  }
  // Ordinary markdown still renders.
  const good = marked.parse('[docs](https://example.com/a?b=1&c=2 "T") and `a < b`');
  if (!good.includes('href="https://example.com/a?b=1&amp;c=2"') || !good.includes('rel="noopener noreferrer"')) fail(`${name}: ordinary link broke: ${good}`);
}

if (failures) { console.error(`${failures} failure(s)`); process.exit(1); }
console.log('export templates: all hostile markdown neutralised');
