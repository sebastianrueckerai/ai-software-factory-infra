// The factory's update of this repository (factory/update.yaml).
//
//   node factory/update.mjs list           moves every unit, prints each unit that moved
//                                          as one JSON line {"name", "from", "to", "packages"}
//   node factory/update.mjs apply [unit…]  moves the named units, every unit when it
//                                          names none, and prints the pull request's text
//
// A unit is "go <module>", a module go.mod requires directly, which moves to its
// newest version of the same major, or "npm <package>", a package of
// web/package.json, which moves to the newest version its range allows.
// A unit that cannot move stays as it was, and the text names it with why.
// packages names the package a unit moves as OSV names it, so the factory's
// daily scan starts apply for the unit when it finds a vulnerability there.
// The project keeps no pin in the factory's store, so UPDATE_REFUSED names none.
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, writeFileSync } from "node:fs";

const run = (cmd, args, cwd = ".") =>
  execFileSync(cmd, args, { cwd, encoding: "utf8", stdio: ["ignore", "pipe", "inherit"] });
const why = (err) => String(err.stderr || err.message).trim().split("\n").slice(-3).join(" | ");

function moveGo(names, failed) {
  const listed = run("go", ["list", "-m", "-u", "-f",
    "{{if and (not .Main) (not .Indirect) .Update}}{{.Path}} {{.Version}} {{.Update.Version}}{{end}}", "all"]);
  const moved = [];
  for (const line of listed.split("\n").filter(Boolean)) {
    const [path, from, to] = line.split(" ");
    if (names && !names.includes(path)) continue;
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

function npmVersions() {
  const pkg = JSON.parse(readFileSync("web/package.json", "utf8"));
  const lock = JSON.parse(readFileSync("web/package-lock.json", "utf8"));
  return Object.fromEntries(Object.keys({ ...pkg.dependencies, ...pkg.devDependencies })
    .map((n) => [n, lock.packages?.[`node_modules/${n}`]?.version]));
}

function moveNpm(names, failed) {
  const before = npmVersions();
  try {
    run("npm", ["update", ...(names ?? []), "--package-lock-only", "--ignore-scripts", "--no-audit", "--no-fund"], "web");
  } catch (err) {
    failed.push(`npm ${(names ?? ["every package"]).join(", ")}: ${why(err)}`);
    return [];
  }
  const after = npmVersions();
  return Object.keys(after).filter((n) => before[n] && after[n] && before[n] !== after[n])
    .map((n) => ({ name: `npm ${n}`, from: before[n], to: after[n], packages: [{ ecosystem: "npm", name: n }] }));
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
  ...(npmNames === null || npmNames.length > 0 ? moveNpm(npmNames, failed) : []),
];
if (command === "list") {
  for (const u of moved) console.log(JSON.stringify(u));
  for (const f of failed) console.error(`not moved: ${f}`);
} else {
  const lines = (head, items) => (items.length ? `${head}:\n${items.map((i) => `- ${i}`).join("\n")}\n` : "");
  process.stdout.write([lines("Moved", moved.map((u) => `${u.name} ${u.from} → ${u.to}`)),
    lines("Not moved, kept as they were", failed)].filter(Boolean).join("\n") || "Nothing moved.\n");
}
