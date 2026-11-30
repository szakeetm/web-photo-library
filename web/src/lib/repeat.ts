// Asking the server again and again (a job's progress, a server coming back): one request at a
// time, the next `ms` after the last one finished (on a slow link they don't pile up).

/** Runs `step` every `ms` (first right away with `now`) until it returns true or the returned
 *  function is called. A step already on its way when stopped finishes, but no other starts. */
export function repeat(step: () => unknown, ms: number, { now = false } = {}): () => void {
	let stopped = false;
	let t: ReturnType<typeof setTimeout> | undefined;
	const run = async () => {
		let done: unknown = false;
		try {
			done = await step();
		} catch {
			/* the step's own business; it is tried again */
		}
		if (!stopped && done !== true) t = setTimeout(run, ms);
	};
	if (now) run();
	else t = setTimeout(run, ms);
	return () => {
		stopped = true;
		clearTimeout(t);
	};
}
