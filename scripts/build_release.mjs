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

// 2. Parse .gitignore into ordered match rules (supports !negations, *, /, trailing /)
function globToRegex(glob) {
  let out = "";
  for (let i = 0; i < glob.length; i++) {
    const ch = glob[i];
    if (ch === "*") {
      if (glob[i + 1] === "*") {
        out += ".*";
        i++;
      } else {
        out += "[^/]*";
      }
    } else if (ch === "?") {
      out += "[^/]";
    } else if ("\\^$.|+()[]{}".includes(ch)) {
      out += "\\" + ch;
    } else {
      out += ch;
    }
  }
  return out;
}

function loadGitignoreRules(gitignorePath) {
  if (!existsSync(gitignorePath)) return [];
  const rules = [];
  const lines = readFileSync(gitignorePath, "utf8").split(/\r?\n/);
  for (const raw of lines) {
    const line = raw.trim();
    if (!line || line.startsWith("#")) continue;

    const negated = line.startsWith("!");
    let pat = negated ? line.slice(1).trim() : line;
    const dirOnly = pat.endsWith("/");
    if (dirOnly) pat = pat.slice(0, -1);

    const anchored = pat.startsWith("/");
    if (anchored) pat = pat.slice(1);

    const hasSlash = pat.includes("/");
    const rxBody = globToRegex(pat);
    const regex = hasSlash || anchored
      ? new RegExp(`^${rxBody}$`, "i")
      : new RegExp(`(^|/)${rxBody}$`, "i");

    rules.push({ negated, dirOnly, regex });
  }
  return rules;
}

const gitignoreRules = loadGitignoreRules(join(REPO_ROOT, ".gitignore"));

function isGitignored(relPath, isDir) {
  let ignored = false;
  for (const rule of gitignoreRules) {
    if (rule.dirOnly && !isDir) continue;
    if (rule.regex.test(relPath)) {
      ignored = !rule.negated;
    }
  }
  return ignored;
}

const releaseName = `Splitgate-Reborn-v${version}`;
const releaseRoot = join(REPO_ROOT, "Release");
const stageDir = join(releaseRoot, releaseName);
const payloadDir = join(stageDir, "Splitgate Reborn");
const zipPath = join(releaseRoot, `${releaseName}.zip`);

console.log(`Building ${releaseName} (using .gitignore rules: ${gitignoreRules.length})...`);

// Clean previous stage/zip for this version
rmSync(stageDir, { recursive: true, force: true });
rmSync(zipPath, { force: true });
mkdirSync(payloadDir, { recursive: true });

function ensureDir(dir) {
  mkdirSync(dir, { recursive: true });
}

function copyFileClean(src, dst) {
  if (!existsSync(src)) {
    console.warn(`WARNING: Missing file skipped -> ${relative(REPO_ROOT, src)}`);
    return;
  }
  ensureDir(dirname(dst));
  copyFileSync(src, dst);
}

function shouldIncludeUe4ssItem(rel, entry) {
  const isDir = entry.isDirectory();

  // Always keep LoadingScreen Scripts & config.json even if .gitignore has LoadingScreen/*
  if (
    rel === "ue4ss/SplitgateMods/LoadingScreen" ||
    /^ue4ss\/SplitgateMods\/LoadingScreen\/(Scripts|config\.json)/i.test(rel)
  ) {
    return true;
  }
  if (/^ue4ss\/SplitgateMods\/LoadingScreen\/loading\/.+/i.test(rel) && entry.name !== ".gitkeep") {
    return false;
  }
  if (/^ue4ss\/SplitgateMods\/LoadingScreen\/.*\.(png|jpg|jpeg)$/i.test(rel)) {
    return false;
  }

  // Respect .gitignore (with exception of UE4SS.dll / dwmapi.dll if ever added there)
  if (isGitignored(rel, isDir)) return false;

  // Extra release safety exclusions
  if (rel === "ue4ss/SplitgateMods/BetterFOV") return false;
  if (rel === "ue4ss/SplitgateMods/WallRun/wallrun_native.old.dll") return false;
  if (/\.(log|orig)$/i.test(entry.name)) return false;

  return true;
}

function copyDirFiltered(srcDir, dstDir) {
  if (!existsSync(srcDir)) return;
  ensureDir(dstDir);
  for (const entry of readdirSync(srcDir, { withFileTypes: true })) {
    const srcPath = join(srcDir, entry.name);
    const dstPath = join(dstDir, entry.name);
    const rel = relative(REPO_ROOT, srcPath).replace(/\\/g, "/");
    if (!shouldIncludeUe4ssItem(rel, entry)) continue;
    if (entry.isDirectory()) {
      copyDirFiltered(srcPath, dstPath);
    } else {
      copyFileClean(srcPath, dstPath);
    }
  }
}

// 3. Copy top-level docs/licenses into Release/Splitgate-Reborn-vX.Y.Z/
for (const docFile of ["LICENSE", "README.md", "THIRD_PARTY_LICENSES.md"]) {
  copyFileClean(join(REPO_ROOT, docFile), join(stageDir, docFile));
}

// 4. Copy Splitgate Reborn/ payload (dwmapi.dll, install_patch.bat, ue4ss/)
copyFileClean(join(REPO_ROOT, "dwmapi.dll"), join(payloadDir, "dwmapi.dll"));
copyFileClean(join(REPO_ROOT, "install_patch.bat"), join(payloadDir, "install_patch.bat"));
copyDirFiltered(join(REPO_ROOT, "ue4ss"), join(payloadDir, "ue4ss"));

// Ensure clean empty templates for HostAdmin banlist.json & whitelist.json in release
const hostAdminDst = join(payloadDir, "ue4ss", "SplitgateMods", "HostAdmin");
if (existsSync(hostAdminDst)) {
  writeFileSync(join(hostAdminDst, "banlist.json"), '{\n  "version": 1,\n  "bans": []\n}\n', "utf8");
  writeFileSync(join(hostAdminDst, "whitelist.json"), '{\n  "version": 1,\n  "whitelisted_ids": []\n}\n', "utf8");
}

// 5. Generate SHA256SUMS.txt inside stageDir (for all DLLs inside Splitgate Reborn/)
function collectMatching(dir, regex) {
  const out = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) {
      out.push(...collectMatching(full, regex));
    } else if (regex.test(entry.name)) {
      out.push(full);
    }
  }
  return out;
}

function sha256File(filePath) {
  return createHash("sha256").update(readFileSync(filePath)).digest("hex");
}

const dllFiles = collectMatching(payloadDir, /\.dll$/i).sort();
const innerSumLines = dllFiles.map((f) => {
  const rel = relative(stageDir, f).replace(/\\/g, "/");
  return `${sha256File(f)}  ${rel}`;
});
writeFileSync(join(stageDir, "SHA256SUMS.txt"), innerSumLines.join("\n") + "\n", "utf8");

// 6. Create ZIP archive via PowerShell Compress-Archive
console.log(`Creating ZIP -> ${relative(REPO_ROOT, zipPath)}...`);
execFileSync(
  "powershell.exe",
  [
    "-NoProfile",
    "-Command",
    `$ProgressPreference = 'SilentlyContinue'; Compress-Archive -Path "${stageDir}\\*" -DestinationPath "${zipPath}" -CompressionLevel Optimal`,
  ],
  { stdio: "inherit" }
);

// 7. Generate Release/SHA256SUMS.txt (ZIP + DLLs) for GitHub Release upload
const releaseSumLines = [
  `${sha256File(zipPath)}  ${releaseName}.zip`,
  ...innerSumLines,
];
writeFileSync(join(releaseRoot, "SHA256SUMS.txt"), releaseSumLines.join("\n") + "\n", "utf8");

const zipSizeMB = (statSync(zipPath).size / (1024 * 1024)).toFixed(2);
console.log("Done!");
console.log(`  Folder:    ${stageDir}`);
console.log(`  ZIP:       ${zipPath} (${zipSizeMB} MB)`);
console.log(`  Checksums: ${join(releaseRoot, "SHA256SUMS.txt")}`);
