
const fs = require('fs');
const path = require('path');
const cheerio = require('cheerio');
const JavaScriptObfuscator = require('javascript-obfuscator');

function processHtml() {
  const inputPath = path.join(__dirname, 'index.html');
  const outputDir = path.join(__dirname, 'dist');
  const outputPath = path.join(outputDir, 'index.html');

  if (!fs.existsSync(inputPath)) {
    console.error('Error: index.html not found');
    process.exit(1);
  }

  if (!fs.existsSync(outputDir)) {
    fs.mkdirSync(outputDir, { recursive: true });
  }

  // Qcard本体のインラインJSを難読化
  const html = fs.readFileSync(inputPath, 'utf8');
  const $ = cheerio.load(html, { decodeEntities: false });

  $('script').each((_, el) => {
    const src = $(el).attr('src');

    if (!src) {
      const code = $(el).html();

      if (code && code.trim().length > 0) {
        try {
          const obfuscated = JavaScriptObfuscator.obfuscate(code, {
            compact: true,
            controlFlowFlattening: true,
            controlFlowFlatteningThreshold: 0.75,
            deadCodeInjection: true,
            deadCodeInjectionThreshold: 0.4,
            stringArray: true,
            stringArrayEncoding: ['base64'],
            stringArrayThreshold: 0.8,
            renameGlobals: false
          }).getObfuscatedCode();

          $(el).html(obfuscated);
        } catch (err) {
          console.error('Obfuscation failed for script block:', err);
        }
      }
    }
  });

  fs.writeFileSync(outputPath, $.html(), 'utf8');
  console.log('Successfully obfuscated index.html -> dist/index.html');

  // 管理者ページをそのままdistへコピー
  const adminInput = path.join(__dirname, 'qcard_admin_usage.html');
  const adminOutput = path.join(outputDir, 'qcard_admin_usage.html');

  if (!fs.existsSync(adminInput)) {
    console.error('Error: qcard_admin_usage.html not found');
    process.exit(1);
  }

  fs.copyFileSync(adminInput, adminOutput);
  console.log('Copied qcard_admin_usage.html -> dist/qcard_admin_usage.html');
}

processHtml();
