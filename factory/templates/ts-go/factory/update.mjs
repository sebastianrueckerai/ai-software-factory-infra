// The factory's update of this repository (factory/update.yaml).
//
//   node factory/update.mjs list           moves every unit, prints each unit that moved
//                                          as one JSON line {"name", "from", "to", "packages"}
//   node factory/update.mjs apply [unit…]  moves the named units, every unit when it
//                                          names none, and prints the pull request's text
//
// A unit is "go <module>", a module go.mod requires, directly or indirectly, which moves
// to its newest version of the same major, or "npm <package>", a package of
// web/package-lock.json, which moves to the newest version the ranges allow.
// A unit that cannot move stays as it was, and the text names it with why.
// packages names each package a unit moves as OSV names it, an npm unit's those its
// move takes along, so the factory's daily scan starts apply for the unit when it finds
// a vulnerability there. The project keeps no pin in the factory's store, so
// UPDATE_REFUSED names none.
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, writeFileSync } from "node:fs";

const run = (cmd, args, cwd = ".") =>
  execFileSync(cmd, args, { cwd, encoding: "utf8", stdio: ["ignore", "pipe", "inherit"] });
const why = (err) => String(err.stderr || err.message).trim().split("\n").slice(-3).join(" | ");

function moveGo(names, failed) {
  const required = new Set((JSON.parse(run("go", ["mod", "edit", "-json"])).Require ?? []).map((r) => r.Path));
  const listed = run("go", ["list", "-m", "-u", "-f",
    "{{if and (not .Main) .Update}}{{.Path}} {{.Version}} {{.Update.Version}}{{end}}", "all"]);
  const moved = [];
  for (const line of listed.split("\n").filter(Boolean)) {
    const [path, from, to] = line.split(" ");
    if (!required.has(path) || (names && !names.includes(path))) continue;
    const kept = { mod: readFileSync("go.mod"), sum: existsSync("go.sum") ? readFileSync("go.sum") : null };
    try {
      run("go", ["get", `${path}@${to}`]);
      run("go", ["mod", "tidy"]);
      moved.push({ name: `go ${path}`, from, to, packages: [{ ecosystem: "Go", name: path }] });
    } catch (err) {
      writeFileSync("go.mod", kept.mod);
      if (kept.sum) writeFileSync("go.sum", kept.sum);
      failed.push(`go ${path} ${from} → ${to}: ${why(err)}`);
    }
  }
  return moved;
}

const lockFile = "web/package-lock.json";

// lockVersions are the versions of each package the lock holds, by name.
function lockVersions() {
  const versions = {};
  for (const [path, entry] of Object.entries(JSON.parse(readFileSync(lockFile, "utf8")).packages ?? {})) {
    const at = path.lastIndexOf("node_modules/");
    if (at >= 0 && entry.version) (versions[path.slice(at + "node_modules/".length)] ??= new Set()).add(entry.version);
  }
  return versions;
}

// lockMoves are the packages whose versions differ between before and after, by name,
// each with the versions it left and took.
function lockMoves(before, after) {
  const moves = {};
  for (const name of Object.keys(after).sort()) {
    const from = [...(before[name] ?? [])].filter((v) => !after[name].has(v));
    const to = [...after[name]].filter((v) => !before[name]?.has(v));
    if (before[name] && from.length + to.length > 0) moves[name] = { from: from.join(", "), to: to.join(", ") };
  }
  return moves;
}

function npmUpdate(names) {
  run("npm", ["update", ...names, "--package-lock-only", "--ignore-scripts", "--no-audit", "--no-fund"], "web");
}

// moveNpm moves the named packages, every package when names is null, and returns each
// package that moved. perUnit returns the units instead: each moved package that moves by
// its own name from the lock as it was, with every package that its move takes along,
// such as one its parent pins exactly. The lock ends with every package moved.
function moveNpm(names, failed, perUnit) {
  const kept = readFileSync(lockFile);
  const before = lockVersions();
  try {
    npmUpdate(names ?? []);
  } catch (err) {
    failed.push(`npm ${(names ?? ["every package"]).join(", ")}: ${why(err)}`);
    return [];
  }
  const all = lockMoves(before, lockVersions());
  if (!perUnit) return Object.entries(all).map(([n, m]) => ({ name: `npm ${n}`, ...m }));
  const moved = readFileSync(lockFile);
  const units = [];
  for (const name of Object.keys(all)) {
    writeFileSync(lockFile, kept);
    try {
      npmUpdate([name]);
    } catch (err) {
      failed.push(`npm ${name}: ${why(err)}`);
      continue;
    }
    const takes = lockMoves(before, lockVersions());
    if (takes[name]) {
      units.push({ name: `npm ${name}`, ...takes[name], packages: Object.keys(takes).map((n) => ({ ecosystem: "npm", name: n })) });
    }
  }
  writeFileSync(lockFile, moved);
  return units;
}

const [command, ...units] = process.argv.slice(2);
if ((command !== "list" && command !== "apply") || (command === "list" && units.length > 0)) {
  console.error("usage: node factory/update.mjs list | apply [unit…]");
  process.exit(2);
}
const of = (kind) => (units.length === 0 ? null : units.filter((u) => u.startsWith(kind + " ")).map((u) => u.slice(kind.length + 1)));
const goNames = of("go");
const npmNames = of("npm");
const failed = [];
const moved = [
  ...(goNames === null || goNames.length > 0 ? moveGo(goNames, failed) : []),
  ...(npmNames === null || npmNames.length > 0 ? moveNpm(npmNames, failed, command === "list") : []),
];
if (command === "list") {
  for (const u of moved) console.log(JSON.stringify(u));
  for (const f of failed) console.error(`not moved: ${f}`);
} else {
  const lines = (head, items) => (items.length ? `${head}:\n${items.map((i) => `- ${i}`).join("\n")}\n` : "");
  process.stdout.write([lines("Moved", moved.map((u) => `${u.name} ${u.from} → ${u.to}`)),
    lines("Not moved, kept as they were", failed)].filter(Boolean).join("\n") || "Nothing moved.\n");
}
