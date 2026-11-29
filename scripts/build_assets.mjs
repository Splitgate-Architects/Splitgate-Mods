import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { dirname, join, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = existsSync(join(process.cwd(), "version.json"))
  ? process.cwd()
  : resolve(__dirname, "..");

// ============================================================================
// Configure Asset Folders Here (easy to extend in the future!)
// - src:          Source folder relative to repo root
// - dst:          Target path inside the release/ZIP folder
// - recursive:    Copy subfolders too (default: true)
// - includeExt:   Optional RegExp to only include matching file extensions
// - excludeNames: Optional array of filenames to skip
// ============================================================================
const ASSET_SOURCES = [
  {
    src: "ue4ss/SplitgateMods/BetterMusic/music",
    dst: "ue4ss/SplitgateMods/BetterMusic/music",
    recursive: true,
    excludeNames: [".gitkeep"],
  },
  {
    src: "ue4ss/SplitgateMods/LoadingScreen/loading",
    dst: "ue4ss/SplitgateMods/LoadingScreen/loading",
    recursive: true,
    excludeNames: [".gitkeep"],
  },
  {
    src: "ue4ss/SplitgateMods/LoadingScreen",
    dst: "ue4ss/SplitgateMods/LoadingScreen",
    recursive: false,
    includeExt: /\.(png|jpg|jpeg|webp)$/i,
  },
];

// 1. Read version from version.json
const versionFile = join(REPO_ROOT, "version.json");
if (!existsSync(versionFile)) {
  console.error("ERROR: version.json not found at", versionFile);
  process.exit(1);
}
const { version } = JSON.parse(readFileSync(versionFile, "utf8"));
if (!version) {
  console.error("ERROR: 'version' missing in version.json");
  process.exit(1);
}

const assetsName = `Splitgate-Reborn-Assets-v${version}`;
const releaseRoot = join(REPO_ROOT, "Release");
const stageDir = join(releaseRoot, assetsName);
const zipPath = join(releaseRoot, `${assetsName}.zip`);

console.log(`Building ${assetsName}...`);

rmSync(stageDir, { recursive: true, force: true });
rmSync(zipPath, { force: true });
mkdirSync(stageDir, { recursive: true });

let copiedCount = 0;

function copyAssetsFromSource(rule) {
  const srcRoot = join(REPO_ROOT, rule.src);
  const dstRoot = join(stageDir, rule.dst);
  if (!existsSync(srcRoot)) {
    console.warn(`WARNING: Asset folder not found, skipping -> ${rule.src}`);
    return;
  }

  const excludeSet = new Set((rule.excludeNames || []).map((n) => n.toLowerCase()));
  const recursive = rule.recursive !== false;

  function walk(curSrc, curDst) {
    for (const entry of readdirSync(curSrc, { withFileTypes: true })) {
      if (excludeSet.has(entry.name.toLowerCase())) continue;
      const s = join(curSrc, entry.name);
      const d = join(curDst, entry.name);
      if (entry.isDirectory()) {
        if (recursive) walk(s, d);
      } else {
        if (rule.includeExt && !rule.includeExt.test(entry.name)) continue;
        mkdirSync(dirname(d), { recursive: true });
        copyFileSync(s, d);
        copiedCount++;
      }
    }
  }

  walk(srcRoot, dstRoot);
}

for (const rule of ASSET_SOURCES) {
  copyAssetsFromSource(rule);
}

if (copiedCount === 0) {
  console.error("ERROR: No asset files were found to package.");
  process.exit(1);
}

// 2. Create ZIP archive via .NET ZipFile (supports >2GB archives cleanly, unlike Compress-Archive!)
console.log(`Packing ${copiedCount} asset file(s) -> ${relative(REPO_ROOT, zipPath)}...`);
execFileSync(
  "powershell.exe",
  [
    "-NoProfile",
    "-Command",
    `Add-Type -AssemblyName System.IO.Compression.FileSystem; [System.IO.Compression.ZipFile]::CreateFromDirectory("${stageDir}", "${zipPath}", [System.IO.Compression.CompressionLevel]::Optimal, $false)`,
  ],
  { stdio: "inherit" }
);

// 3. Generate SHA-256 checksum for the Assets ZIP
const zipHash = createHash("sha256").update(readFileSync(zipPath)).digest("hex");
const sumPath = join(releaseRoot, `${assetsName}.sha256.txt`);
writeFileSync(sumPath, `${zipHash}  ${assetsName}.zip\n`, "utf8");

const zipSizeMB = (statSync(zipPath).size / (1024 * 1024)).toFixed(2);
console.log("Done!");
console.log(`  Files:    ${copiedCount}`);
console.log(`  Folder:   ${stageDir}`);
console.log(`  ZIP:      ${zipPath} (${zipSizeMB} MB)`);
console.log(`  Checksum: ${sumPath}`);
