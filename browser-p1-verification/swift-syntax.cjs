'use strict';
const fs = require('node:fs');
const path = require('node:path');
const root = path.resolve(__dirname, '..');
const toolRoot = process.argv[2] || '/tmp/nox-browser-swift-parser/node_modules';
const { Parser, Language } = require(path.join(toolRoot, 'web-tree-sitter/web-tree-sitter.cjs'));
function swiftFiles(directory) {
  return fs.readdirSync(directory, { withFileTypes: true }).flatMap(entry => {
    const file = path.join(directory, entry.name);
    return entry.isDirectory() ? swiftFiles(file) : file.endsWith('.swift') ? [file] : [];
  });
}
(async () => {
  await Parser.init();
  const language = await Language.load(path.join(toolRoot, 'tree-sitter-swift/tree-sitter-swift.wasm'));
  const parser = new Parser(); parser.setLanguage(language);
  const directories = ['NoxKit/Sources/NoxBrowser', 'NoxKit/Sources/NoxParsing', 'NoxKit/Tests/NoxBrowserRegressionTests',
                       'Nox/Views/Browser', 'Nox/Views/Sniffer'];
  const extra = ['Nox/PluginImportCoordinator.swift', 'Nox/Views/Settings/CookieManager.swift',
                 'Nox/Views/Settings/CookiesView.swift', 'Nox/Views/Settings/SiteSettingsView.swift',
                 'NoxKit/Sources/NoxCore/Models/ParsedVideo.swift', 'NoxKit/Sources/NoxCore/Models/VideoVariant.swift'];
  const files = [...directories.flatMap(dir => swiftFiles(path.join(root, dir))), ...extra.map(file => path.join(root, file))];
  let failures = 0;
  for (const file of files) {
    const source = fs.readFileSync(file, 'utf8');
    const tree = parser.parse(source);
    function visit(node) {
      if (node.type === 'ERROR' || node.isMissing) {
        console.log(path.relative(root, file) + ':' + (node.startPosition.row + 1) + ':' + (node.startPosition.column + 1) + ' ' + node.type);
        failures++;
      }
      for (const child of node.children) visit(child);
    }
    visit(tree.rootNode);
    tree.delete();
  }
  console.log('Parsed ' + files.length + ' Swift source files; syntax error nodes: ' + failures + '. This is not Swift typechecking or an Apple build.');
  parser.delete();
  process.exitCode = failures ? 1 : 0;
})().catch(error => { console.error(error); process.exitCode = 1; });
