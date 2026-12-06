// Tdarr "Custom JS Function" body for the Shrink Oversized Video flow.
// Pasted verbatim into the flow by scripts/tdarr-shrink-flow.py.
//
// Runs after the restore step, before Compare Duration. Counts the video
// packets in the library original and in the new file and fails the flow if
// the new one has fewer.
//
// Why this exists: Compare Duration reads the CONTAINER duration, which is
// the longest stream in the file. A video stream that stops early (cut by an
// encode, or already short in the release) is hidden by audio that runs on,
// so a truncated encode reads as "100% of original". The frame count sees it.
// Releases whose video is already shorter than their audio pass untouched,
// because the original and the new file have the same count.
//
// Output 1: same number of frames (within tolerance), continue.
// Output 2: frames are missing or the count could not be read: fail the flow
// and keep the original.
module.exports = async (args) => {
  const { spawn } = require('child_process');

  const orig = args.originalLibraryFile._id;
  const enc = args.inputFileObj._id;

  const count = (file) => new Promise((resolve) => {
    let out = '';
    const p = spawn('tdarr-ffprobe', [
      '-v', 'error', '-count_packets', '-select_streams', 'v:0',
      '-show_entries', 'stream=nb_read_packets', '-of', 'csv=p=0', file,
    ]);
    p.stdout.on('data', (d) => { out += d; });
    p.stderr.on('data', (d) => args.jobLog(`frames: ${String(d).trim()}`));
    p.on('error', (e) => { args.jobLog(`frames: ${e}`); resolve(null); });
    p.on('close', () => {
      const n = parseInt(out.trim().split(',')[0], 10);
      resolve(Number.isFinite(n) && n > 0 ? n : null);
    });
  });

  const before = await count(orig);
  const after = await count(enc);
  const fail = (why) => {
    args.jobLog(`frames: ${why}, failing so the original is kept`);
    return { outputFileObj: args.inputFileObj, outputNumber: 2, variables: args.variables };
  };

  if (before === null || after === null) return fail(`could not count video frames (original ${before}, new ${after})`);

  // Muxing can add or drop a stray packet; a cut stream loses seconds.
  const allowed = Math.max(2, Math.floor(before * 0.001));
  args.jobLog(`frames: original ${before}, new ${after}, allowed shortfall ${allowed}`);
  if (before - after > allowed) return fail(`new file is missing ${before - after} video frames`);

  return { outputFileObj: args.inputFileObj, outputNumber: 1, variables: args.variables };
};
