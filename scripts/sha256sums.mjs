import { createHash } from "node:crypto";
import { readdirSync, readFileSync, writeFileSync } from "node:fs";
import { join, relative } from "node:path";

const targetDir = process.argv[2] || "dist";
const outFile = join(targetDir, "SHA256SUMS.txt");

function collectFiles(dir) {
  const results = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) {
      results.push(...collectFiles(full));
    } else if (/\.(zip|dll)$/i.test(entry.name)) {
      results.push(full);
    }
  }
  return results;
}

const lines = collectFiles(targetDir)
  .sort()
  .map((file) => {
    const hash = createHash("sha256").update(readFileSync(file)).digest("hex");
    const rel = relative(targetDir, file).replace(/\\/g, "/");
    return `${hash}  ${rel}`;
  });

writeFileSync(outFile, lines.join("\n") + "\n", "utf8");
console.log(`Wrote ${lines.length} checksums -> ${outFile}`);