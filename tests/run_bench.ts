import { LuaFactory } from "wasmoon";
import * as fs from "fs";
import * as path from "path";

async function main() {
  const factory = new LuaFactory();
  const lua = await factory.createEngine();

  lua.global.set("print", (...args: any[]) => {
    console.log(...args.map(arg => (typeof arg === "object" ? JSON.stringify(arg) : String(arg))));
  });

  lua.global.set("readProjectFile", (relativePath: string) => {
    const fullPath = path.resolve(process.cwd(), "..", relativePath);
    if (!fs.existsSync(fullPath)) {
      throw new Error(`File not found: ${fullPath}`);
    }
    return fs.readFileSync(fullPath, "utf-8");
  });

  console.log("SpectrumDB overhead benchmark");
  const benchPath = path.resolve(process.cwd(), "bench.lua");
  await lua.doString(fs.readFileSync(benchPath, "utf-8"));
  process.exit(0);
}

main().catch(err => {
  console.error("Benchmark failed:", err);
  process.exit(1);
});
