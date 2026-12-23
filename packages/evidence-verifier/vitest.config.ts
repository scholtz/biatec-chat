import { defineConfig } from "vitest/config";

// Many tests run the command, or a real process, dozens of times: more than the default 5 s on a busy machine.
export default defineConfig({ test: { testTimeout: 30_000 } });
