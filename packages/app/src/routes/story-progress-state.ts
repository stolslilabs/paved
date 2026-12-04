import type { StorySourceState } from "../data/story";
import { errorDetail } from "./error-detail";

/** The chain's Story read as `StoryProgressState` shows it (#1192): being read, or its error with the detail and Retry. */
export function progressState(source: StorySourceState & { kind: "loading" | "error" }) {
  return source.kind === "loading"
    ? ({ kind: "loading" } as const)
    : ({ kind: "error", message: source.error.message, detail: errorDetail(source.error), onRetry: source.retry } as const);
}
