# Hutter Prize Judging Assistance

This repository minimizes the manual work required to evaluate a Hutter Prize
submission. `judging_assistance.sh` rebuilds and runs the submitted software,
enforces the technical resource limits, verifies the result, and records the
evidence and proposed score for human review. 

Entrant-provided processes run within Docker containers to minimize the risk of
an adversarial entry. The security model is conditioned on the Linux kernel
confining those containers being hardened against
[container escape](https://docs.docker.com/engine/security/#linux-kernel-capabilities).
The judging system neither requires nor provisions a virtual machine. The
underlying host environment may provide an additional virtualization boundary,
but that boundary does not replace the required container-kernel hardening.

The authoritative rules remain the
[Hutter Prize detailed rules](https://www.hutter1.net/prize/hrules.htm).
Entrants should follow [ENTRANT_INSTRUCTIONS.md](ENTRANT_INSTRUCTIONS.md).

Each entry declares a `QUALIFICATION_OS` catalog alias in `entry.env`. The
Linux worker currently provides `ubuntu-20.04`, `ubuntu-22.04`, and
`ubuntu-24.04`; trusted code maps each alias to a digest-pinned official Docker
image. The selected image supplies one coherent userspace for the common
worker, Geekbench calibration, dependency installation, compilation,
compression, and decompression. Entrant-controlled registry references are not
accepted.

## Obtain the repository

Clone the judging system; large Git LFS objects are excluded from automatic
download. The run scripts obtain only the assets they actually need:

```bash
git clone https://github.com/jabowery/HutterPrizeJudgingAssistant.git
cd HutterPrizeJudgingAssistant
```

A source tar/zip can also run an external, fully populated submission: the
pinned Linux Geekbench and UPX archives can be fetched from their publishers
without Git metadata. Only the optional public example requires its LFS-only
artifacts to be present or cached, or a Git clone from which to fetch them.

See [Asset downloads and cache](#asset-downloads-and-cache) for cache locations
and the optional example's first-download requirements.

## Host requirements

A formal run requires:

- an x86-64 Linux host with at least 16 GiB RAM for serial execution, or 32
  GiB for the default adaptive two-worker workflow;
- a local Docker Engine managed by systemd (`docker.service`, system-wide or
  the selected rootless user service); Snap Docker is not supported;
- a maintained Linux kernel providing seccomp, `no_new_privs`, Landlock ABI 3
  or newer, and an enforcing AppArmor or SELinux container profile;
- `git` to obtain the recommended clone and permission to use `sudo` for
  trusted host setup and formal cache control;
- a writable work filesystem with at least 100 GB free, in addition to space
  used by Docker images, the repository, input files, and retained results;
- the exact 1,000,000,000-byte `enwik9` reference and a complete entry
  directory; and
- temporary outbound Internet access for cloning/publisher asset downloads, base
  image and dependency installation, and automatic Geekbench 5 calibration.

On an `apt`-based host, the judging system invokes its separate trusted
`install-host-dependencies.sh` helper through `sudo` when required. That helper
installs and starts Docker Engine and installs Git LFS and the ordinary host
utilities. An installed native Engine, including Docker CE, is reused. If the
selected installation is Snap Docker, HPJA stops before downloading images:
it does not remove the snap, migrate its volumes, or start a competing daemon.
Docker Compose is not used. Entrant build dependencies are installed
inside the declared qualification image, not on the host. The security
preflight verifies the Docker and kernel confinement conditions before any
entrant-provided code is unpacked or executed. Rootless Docker or user-namespace
remapping adds an identity boundary but is currently advisory rather than
mandatory.

## Run

From the repository root:

```bash
./judging_assistance.sh ../HutterPrizeSubmissions/NAME
```

Real contestant material must be stored outside this Git repository. The
repository-root `Entries/` path is ignored as a last-resort safeguard and is
not a supported working location. The public, noncompetitive fixture remains
available at `examples/well-formed-entry`.

For the default one-billion-byte `enwik9` run, the orchestrator automatically
uses adaptive two-worker screening when the host has enough RAM, falling back
to serial execution otherwise. It also enables process-tree accounting,
cold-cache eviction and verification, automatic Geekbench calibration, and a
`Work/` directory on the repository filesystem. If that filesystem lacks 100
GB free, use
`--work-root DIR` to select another local filesystem. `--geekbench-score N`
reuses a separately verified Geekbench 5 single-core score. The explicit
resource, concurrency, cache, and strict-execution options remain available for
diagnostic tests; they are not part of the ordinary formal invocation.

To test entrant source before a submitted archive is available, run:

```bash
./judging_assistance.sh --source-only ../HutterPrizeSubmissions/NAME
```

This diagnostic skips the submitted decompression phase, builds the declared
compressor (and separate decompressor, if applicable), compresses `enwik9`, and
always decompresses and verifies the generated archive. It records
`SOURCE_ONLY_PASS`, not a full technical judging verdict, because no submitted
archive was qualified.

To compare against a submitted archive **without running it**, use:

```bash
./judging_assistance.sh --compression-first ../HutterPrizeSubmissions/NAME
```

This rebuilds the compressor and compresses `enwik9`. It then prints both archive
SHA-256 values and `MATCH` or `MISMATCH`, and saves them in the run's
`checksum.env`. In either case it decompresses the **generated** archive and
checks the output byte-for-byte against `enwik9`. The submitted archive must be
present in the entry directory. A mismatch is reported separately from the
generated archive's qualification verdict. If compression exceeds a formal
limit but finishes and exports a complete archive, the comparison and
decompression still run; the compression failure remains on record.

## Optional Google Cloud host

`launch-cloud-judging.sh` provides the complete setup path for a disposable
Google Compute Engine host. This is an optional way to obtain suitable hardware,
not a required security boundary and not a substitute for the Linux-container
security preflight. Run it locally from the repository root, using the gcloud
credentials already selected in the invoking environment:

```bash
./launch-cloud-judging.sh \
  --tags wg-node ../HutterPrizeSubmissions/NAME
```

The launcher performs the following trusted operations before entrant code is
handled:

1. Lists all zones offering the requested machine type, prints the candidate
   list, and tries them until an instance can be allocated. The default machine
   type is `c2d-highmem-2`; use `--machine-type` to override it.
   Use `--region` to restrict discovery or repeated
   `--zone` arguments to supply an ordered list of candidates. Each attempt
   retains the requested machine type and Local SSD selection.
2. Creates a Shielded Ubuntu 24.04 instance with a 200 GB SSD, no attached
   service account, and no OAuth scopes. The default host runs one timed worker
   at a time; select a host with at least 32 GiB RAM for adaptive parallel runs.
3. Applies Ubuntu updates, reboots into the updated kernel, and installs Docker,
   Git LFS, tmux, and the ordinary host utilities.
4. Clones and records the selected judging-system revision and transfers the
   entry. The cloud host downloads the official 322,592,222-byte `enwik9.zip`
   directly from [Matt Mahoney's test-data site](https://www.mattmahoney.net/dc/textdata.html),
   then accepts the extracted file only after its canonical size, MD5, and
   SHA-256 have been verified. Transient SSH operations are retried
   automatically.
5. Starts a dedicated tmux server with 100000 lines of scrollback and runs the
   workflow in a detached session whose output is also written to a log. The
   dedicated server neither reads nor changes the operator's `~/.tmux.conf`
   and does not alter any existing tmux server or session.

Each cloud launch saves a private directory under
`Results/cloud-launch-RUN-ENTRY/` before provisioning begins. The launcher
points you there; commands remain available even if setup fails or terminal
scrollback is lost. From that directory, use:

```bash
./connect.sh        # SSH shell on this instance
./attach.sh         # Attach to this workflow's tmux session
./status.sh         # Current stages and measurements; no archive download
./watch.sh          # Refresh status every 60 seconds; optional interval argument
./report.sh         # Compact numeric/checksum report
./notify.sh         # Alert on wall-time limits or requests for operator attention
./logs.sh           # Follow this workflow's log
./fetch-results.sh  # Save this run to downloads/results.tar.gz; do not extract
./delete-instance.sh # Delete after confirmation, once results are retrieved
```

Every command supports `--help`; `README.txt` describes them. The directory
contains `launch.env` connection metadata (parsed as data, never sourced) and
copies of trusted status tools. Helpers work from any working directory and
after moving the entire run directory or updating the repository. They target
this launch's remote results directory, not a later run on a reused instance.
Status reports setup state until the workflow is launched. Run directories,
logs, results, and any private download URLs are local evidence, not material
to commit or publish without review.

Remote evidence for each new launch lives under its own
`Results/cloud-run-RUN-ENTRY/`, including `workflow.log` and the full judging
results tree. Fetching results includes archives and may be large; the saved
bundle is validated before replacing any prior download and is never extracted
or executed automatically. The instance remains billable after completion or
setup failure; deletion destroys its Local SSD, including unretrieved results.

For local or downloaded results, use
`./judging-status.sh Results/full-RUN-NAME`, or omit the path to select the
latest run under `Results/`.

The overview shows stage verdicts, last observed wall time and projections,
operator-attention notices, and explicitly labelled submitted versus rebuilt
artifacts. A copied results tree is a snapshot, not confirmation that a cloud
process is still running. At the bottom of each refresh, read **Worker now** on
the compression and decompression rows. `RUNNING` means Docker observed a
non-zombie contestant process in that attempt’s container, even if there is
no output file or ETA yet. `NOT RUNNING` means the container has exited or
been removed; `UNKNOWN` means the watcher could not verify the process.
`NO ATTEMPT RECORDED` means there is no worker attempt to check for that
stage. The separate **Recorded result** column stays blank (—) until there
is a result. A live orchestrator alone does not establish worker liveness.

Before starting tmux on a new or reused cloud host, the launcher enables and
verifies systemd user lingering so that the last SSH logout does not tear
down the runner. The updated watcher requires a launch record with that
verification and checks the VM's numeric ID before opening SSH, so a reused
instance name cannot silently redirect the watch. Unsuccessful polls report
UNKNOWN. Previously saved helpers are not updated in place. For an older launch without verified logout
protection, inspect from an already-open guest shell, or use the VM's
Observability chart without SSH (CPU usage does not identify a process).

The high-level report includes size accounting and record improvement,
Geekbench score and time allowance, measured wall and CPU times, formal peak
RSS and its limit, sampled peak allocated work storage, cgroup peak memory
(including cache), and archive/output MD5 and SHA-256 checksums. New runs save
the complete report in `final-report.txt` and record measured MD5s alongside
SHA-256 in the verification evidence.

To obtain just these numbers without downloading the result tree, add
`--report-only` to a local or cloud status query. For example:

```bash
./judging-status.sh --instance hpja-c2d8 --zone africa-south1-a \
  --project "$(gcloud config get-value project)" --report-only
```

This view selects verdicts and measurements, excluding raw logs, URLs, host
paths and copied entrant scripts. It does not certify that the full `Results/`
tree is suitable for publication. For completed older runs, report-only mode
can compute missing archive MD5s from retained files. If a decompressed MD5
was not measured, the report either identifies an inference from verified
canonical `enwik9` or says it was not recorded; it never invents a measurement.

While a compression or decompression invocation is running, the trusted
runtime supervisor writes one status line per minute to the tmux session and
its log. It reports wall elapsed and remaining allowance for cost tracking,
cumulative cgroup CPU time as utilization telemetry, allocated work storage,
current cgroup memory, and the declared output artifact's current size. For
decompression, the expected output is the declared corpus size. For a full
submission's rebuilt compression, the submitted archive size supplies the
reference endpoint. When stderr includes a complete line such as
`progress 21.60 %`, status and watch show the entrant's own percentage,
when it was observed, sample age, linear estimated UTC finish, and signed
deadline margin. The estimate uses elapsed wall time **at the sample** divided
by its fraction complete. Re-reading an unchanged value does not move the
worker's ETA. Entrant telemetry never changes resource notices, verdicts, or
whether a worker continues. The separate byte-based estimate measures output
growth, not the entrant's reported progress.

For a cloud run already in progress on an older image, use the **updated
checkout's** `./judging-status.sh --launch-record /path/to/launch.env --watch 60`.
It reads a bounded tail of that attempt's stderr without changing the VM or
restarting the worker. It uses the last write time only if the progress record
ends the live log; otherwise it reports the percentage without an ETA. The
original run's `watch.sh` still uses its saved version.

Once the executable creates a nonempty output, the status
also reports byte progress, linearly projected total wall time, and projected
margin against the allowance. If the output does not yet exist, the supervisor
also looks for the largest regular input file being consumed sequentially
through a read-only file descriptor in the isolated run directory. A usable
kernel file position is reported as `read-cursor`, with separately labelled
`read-linear-*` progress, total-time projection, and allowance margin fields.
This fallback requires no entrant cooperation and can provide early cost
guidance during stages that defer output creation.

Use wall elapsed, not CPU time, for a cloud-cost decision. Both projections are
operational telemetry, not formal or guaranteed codec-completion percentages,
and the judging system never declares a formal failure from a projection.
Output may be nonlinear; the read-cursor fallback may be unavailable or
misleading for memory-mapped, positional, random, repeated, or multi-file I/O.
An operator may use the evidence to stop an uneconomic run, while only a completed measurement
can establish the formal time result. The formal process-tree peak-RSS result
likewise remains the post-run measurement recorded in the evidence.

For a full submission, the default scheduler prepares the submitted
decompressor and rebuilt compressor independently, evicts and verifies both
inputs while neither container is running, and then releases both through one
start gate. In serial and parallel runs, two consecutive one-minute samples
with no usable projection, or two that project an overrun, trigger an
`OPERATOR_ATTENTION:` notice. A forecast never fails, stops, or restarts a
worker. If one parallel worker fails, the other continues and the operator is
notified. Use `--serial` up front to avoid contention. Because two
16 GiB execution cgroups cannot safely coexist on a 16 GiB host, adaptive mode
requires at least 32 GiB of host RAM and automatically falls back to serial on
a smaller machine.

Run `./notify.sh` on the desktop to check the launch's existing workflow log
immediately and then every 60 seconds. A worker's `FAIL_TIME:` notice takes
priority over a projection advisory. A status sample with zero wall time
remaining also raises an alert, but is not itself a verdict. The watchdog
rings the terminal bell, uses `notify-send` when available, and exits 3 on
the first event. A failed SSH or log read raises a monitoring warning and
is retried; silence is not an all-clear. Notifications do not stop the worker
or release the instance. To use an updated notifier with an older launch,
run `scripts/watch-cloud-judging.sh --launch-record /path/to/launch.env`
from the updated checkout; the saved helpers are not overwritten.

To run the **supplied compressor** on this checkout's `enwik9`:

```bash
./compress-entry.sh ../Entries/Wolk
```

This uses the binary named by `COMPRESSOR` in `entry.env`. It does not run
`build.sh` or decompress anything. It prints the generated archive's path
under `Results/` and SHA-256, and reports `MATCH` or `MISMATCH` when the entry
includes `SHA256SUMS`. The submitted archive is never overwritten.

To **rebuild** the compressor for a compression-only diagnostic, pass `--compression-only` to either
`judging_assistance.sh` or `launch-cloud-judging.sh`. The system builds the
compressor and runs compression alone, retaining the generated archive and
measurements. It does not run either submitted or generated-archive
decompression. Calibration, storage and security preflights, cold-cache
controls, and runtime resource limits still apply. The result is labelled
`COMPRESSION_ONLY_PASS`, not a full qualification. Unlike `--source-only`,
this mode does not qualify the generated archive. The cloud launcher neither
uploads nor downloads unused submitted archive/decompressor artifacts.

For example, request a 16 GiB C2D host with a local NVMe work filesystem:

```bash
./launch-cloud-judging.sh \
  --compression-only \
  --project YOUR_PROJECT \
  --machine-type c2d-highcpu-8 \
  --threads-per-core 1 \
  --local-ssd-nvme \
  --boot-disk-size 90GB \
  /path/to/external/submission
```

Only the new cloud host's Geekbench score is used by default; a desktop
calibration is not reused. The instance remains allocated after the run;
retrieve the archive and evidence before deleting it.

To compare archives and then qualify the **generated** archive on the same
16 GiB host, use `--compression-first` in place of `--compression-only` in
the command above. The launcher requires a local submitted archive or an
HTTPS `ARCHIVE` in `entry.env`; if neither is supplied, it stops before
provisioning. Add `--dry-run` to preview the remote command without renting a VM.

The 200 GB boot-disk default is intentional. The worker must still have the
full 100 GB run allowance free after the operating system, Docker images,
dependency layers, repository, inputs, and retained evidence have consumed
space; a nominal 120 GB boot disk can fail that precondition.

For an entry whose declared storage behavior warrants a local NVMe work
filesystem, select a machine type and disk explicitly. For example, the
following requests C2D with 32 GiB RAM, one hardware thread per core, and one
ephemeral Local SSD:

```bash
./launch-cloud-judging.sh \
  --machine-type c2d-standard-8 \
  --threads-per-core 1 \
  --local-ssd-nvme \
  --boot-disk-size 90GB \
  ../HutterPrizeSubmissions/NAME
```

`--local-ssd-nvme` mounts the attached NVMe disk only at the default work root
`/var/lib/hutter-prize-work`, where the system places disposable runtime files.
The transferred entry, the cloned system, and retained results stay on the
persistent boot disk. Local SSD contents are lost when the instance stops or
is deleted; this is appropriate for the disposable work tree, not for evidence.
The option cannot be combined with `--remote-work-root`.

By default, if `entry.env` provides neither a local archive nor an archive URL,
the launcher selects `--source-only`: it builds the compressor, compresses
`enwik9`, and then qualifies the generated archive. If that artifact is
present, it runs the full submitted-archive workflow. The launcher prints the
exact commands to attach to tmux, retrieve results, and delete the instance.
It deliberately retains the instance after completion or setup failure so
evidence is not destroyed; cloud charges continue until the operator runs the
printed deletion command.

To avoid an unnecessary local upload of a large submitted archive, `ARCHIVE`
may instead be an HTTPS URL in `entry.env`. Its URL path must end in the
artifact's ordinary basename; the launcher downloads it directly on the cloud
host, records its SHA-256, and places it under that basename in the external
submission directory. Add `ARCHIVE_SHA256` to require a particular digest:

```text
ARCHIVE=https://downloads.example.org/entry/archive9
ARCHIVE_SHA256=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
```

The URL form affects only transport of the submitted artifact. The rebuilt
compressor must still create `archive9` (the basename derived from the URL),
and the entry URL is never made available to contestant containers.

If setup is interrupted by a transient SSH failure after the trusted host
bootstrap completed, resume that retained instance instead of provisioning a
second one:

```bash
./launch-cloud-judging.sh \
  --reuse-instance \
  --project PROJECT \
  --zone RETAINED_ZONE \
  ../HutterPrizeSubmissions/NAME
```

The resume path verifies that the instance is running, has the expected
purpose label, has no attached service account, and contains the trusted host
tools. Idempotent SSH operations and uploads are retried automatically.

The normal path does not upload the one-billion-byte local `enwik9`. If the
cloud host cannot reach the official download site, explicitly select the
slower local-upload fallback:

```bash
./launch-cloud-judging.sh \
  --upload-enwik9 ./enwik9 \
  ../HutterPrizeSubmissions/NAME
```

The launcher verifies the local file against the same canonical size and
digests before uploading it.

The local gcloud credentials are used only by the local provisioning process
and are not copied to the instance. Google Cloud otherwise attaches the
project's default Compute Engine service account in many configurations, whose
tokens are available through the metadata server; the provisioner explicitly
uses `--no-service-account` and `--no-scopes` and verifies the result. See the
official
[`gcloud compute instances create` reference](https://docs.cloud.google.com/sdk/gcloud/reference/compute/instances/create).
Entrant code receives neither the Docker socket nor cloud credentials.

All cloud and tmux defaults can be overridden explicitly. For example:

```bash
./launch-cloud-judging.sh \
  --instance-name hutter-qualification-2 \
  --machine-type n4d-highmem-2 \
  --zone us-central1-b \
  --boot-disk-size 240GB \
  ../HutterPrizeSubmissions/NAME
```

To provision only the instance and print its selected zone, use the lower-level
utility:

```bash
./provision-gcp-instance.sh \
  --name hutter-judging-node \
  --region us-central1 \
  --boot-disk-size 200GB
```

The launcher uses the supported `gcloud compute ssh --command` and
`gcloud compute scp` interfaces for remote setup and transfers; see their
official [SSH](https://docs.cloud.google.com/sdk/gcloud/reference/compute/ssh)
and [SCP](https://docs.cloud.google.com/sdk/gcloud/reference/compute/scp)
references. Use `--dry-run` to validate the local entry and display the resolved
execution mode without contacting Google Cloud.

The current Docker worker executes Linux x86/x86-64 entries. The manifest also
defines Windows x86/x86-64 names so the same orchestration contract can be used
by a native Windows worker; this Linux worker rejects a Windows manifest rather
than running it under an unscored compatibility layer.

## Automatic host initialization

Invoke `judging_assistance.sh` as an ordinary user. In a Git clone, when
necessary, it uses the separate `install-host-dependencies.sh` helper to install
trusted host tools, obtains the required assets through the verified cache, and
re-executes the trusted host orchestrator through `sudo` to access Docker. The
customary password prompt is the only required interaction. Results created by
the elevated process are returned to the invoking user's ownership.

The qualification-only `benchmark.sh` and `qualify-archive.sh` wrappers use
the same behavior: invoke them as an ordinary user. Required host privileges
are requested during startup, before Docker image downloads. Benchmarking
builds only the common, entry-independent judging image; it
does not require or inspect an entry source package.

When given one entry directory, `qualify-archive.sh` reads its `entry.env` and
uses the declared archive or decompressor, output name, arguments, payload, and
qualification OS. Explicit artifact and OS options are overrides for diagnostic
use, not information the human official must normally repeat. A batch run
without one unambiguous manifest must specify its common executable and any
required inputs.

For a standalone archive without an `entry.env`, the output name is optional:

```bash
./qualify-archive.sh --executable archive9 /path/to/entry ./enwik9
```

After execution, a separate verifier compares the output with the reference,
even if the archive exceeded its wall-time limit. When the named output is
absent or no name was given, it looks for a single contestant-created regular
file of the reference size in the top-level run directory. It excludes staged
inputs, symlinks and non-plain filenames. If no file qualifies or the choice
is ambiguous, it reports why no comparison was made. A match under a different
name is reported as identical but does not satisfy a specified output name.
The terminal, `report.txt` and `summary.tsv` show the reference comparison
separately from the qualification status. The per-entry `verification.env`
records the selected filename and, for same-size files, the checksums.

Before an execution run, `qualify-archive.sh` automatically runs the
containerized Geekbench calibration when neither `--geekbench-score` nor
`--time-limit-seconds` is supplied. `--geekbench-score N` reuses a separately
verified result, while `--time-limit-seconds N` is a mutually exclusive
diagnostic override. If no manifest and no explicit `--qualification-os` are
available, the trusted catalog fallback is `ubuntu-22.04`.
Automatic calibration evidence is retained within the qualification results
tree. `--preflight-only` remains non-executing and records the time limit as
uncalibrated when no score is supplied.

The Docker socket must not be made world-writable; access to it is
root-equivalent. Contestant executables do not receive that access and run as
UID 65532 in their execution containers.

When the invoking user already has Docker access, the unprivileged workflow
opens a run-scoped `sudo` session for `cold-cache-host-helper.sh` before
downloading images. Subsequent cache evictions use that helper, not a cached
sudo password or another prompt. It accepts only an eviction request (sync and
drop clean caches), not commands or paths, and exits when the workflow closes
its pipes. No sudoers or password-timeout changes are needed. Entrant code
never receives these privileges.

Before any entrant-provided code is unpacked, built, or executed, the
orchestrator runs a host-security preflight. It rejects a non-Linux daemon, a
nonlocal Docker endpoint, inactive seccomp filtering, failure to apply
`no-new-privileges`, a Landlock ABI older than 3, or the absence of a
verifiably enforcing AppArmor or SELinux container profile. It records the
orchestration environment's reported kernel and the Docker daemon's reported
kernel without requiring them to be the same. Thus virtualization supplied by
the underlying environment is neither a prerequisite nor a reason for
rejection. The checks follow Docker's documented
[capability and kernel-isolation model](https://docs.docker.com/engine/security/#linux-kernel-capabilities)
and verify the resulting test container rather than relying only on daemon
configuration.

The preflight records whether rootless Docker or user-namespace remapping maps
container UID 0 away from host UID 0. Their absence currently produces a
warning: entrant executables still run as UID 65532, but that is not a separate
user-namespace boundary. The preflight also warns that local inspection cannot
prove the absence of an unpatched Docker-kernel or Docker Engine vulnerability.
Its complete findings are retained as `host-security.env` in the results tree.

## Formal cold-cache boundary

Filesystem cache is part of the fixed 16 GiB execution environment. A formal
run therefore starts each timed container with its large input absent from the
Linux page cache. For each compression or decompression invocation the
orchestrator performs this sequence:

1. Build, validate, hash, and stage every phase input.
2. Create, but do not start, the timed Docker container.
3. Run `sync` and write `3` to `/proc/sys/vm/drop_caches` on the host Linux
   kernel.
4. Use `mincore(2)` to require zero resident pages for the exact input inode.
5. Start the already-created container.

For compression the checked inode is the `enwik9` bind mount. For a
self-extracting archive it is the exact copy staged for execution; for the
separate-decompressor form it is the staged archive payload. Files created
afresh by the running program do not require pre-run eviction because they
have new inodes. Hashing is completed before eviction so evidence collection
does not re-read the target afterward.

The Linux kernel defines value `3` as dropping clean page cache and reclaimable
dentries and inodes, and explains that `sync` first makes dirty objects eligible
for eviction. It also warns that this operation can cause performance problems,
which is why it is confined to controlled formal testing. See the
[Linux kernel `drop_caches` documentation](https://docs.kernel.org/admin-guide/sysctl/vm.html#drop-caches).

A host-wide lock is held for the complete cache-controlled run, and a second
cache-controlled run is refused. In adaptive two-worker mode both containers
are created first, both targets are evicted and verified while the containers
wait at a common gate, and only then are the two timed processes released. No
orchestrator eviction therefore occurs while a timed process is running. Each
timed phase records its target size and SHA-256, inode identity, eviction
timestamps, page count, resident-page count, and verifier digest in
`cold-cache.env`. The host conditions are recorded in `cold-cache-host.env`.

### WSL 2

The judging system may run inside a WSL 2 Linux guest; it does not prohibit an
underlying virtualization boundary. On a 32 GiB Windows machine, configure the
guest in `%UserProfile%\.wslconfig`, then run `wsl --shutdown` before starting
it again:

```ini
[wsl2]
memory=16GB
swap=0

[experimental]
autoMemoryReclaim=disabled
```

Keep the work directory and `enwik9` on the guest's Linux filesystem, not a
Windows drive exposed under `/mnt/c`, and retain the fixed 16 GiB Docker cgroup
limit. The prelaunch check rejects WSL timed-input/work storage on `drvfs`/`9p`
and rejects nonzero guest swap. WSL does not expose a dependable way for the
script to verify `autoMemoryReclaim=disabled`, so that setting is reported as
an external condition rather than silently assumed.

Linux `drop_caches` cannot evict cache below the guest kernel. Consequently, a
formal WSL result must either use a physical SSD attached directly with
`wsl --mount` or be accompanied by an empirical check on the actual machine
showing that a reread after guest cache eviction causes physical-disk reads
rather than Windows/Hyper-V cache hits. This is a limitation of the underlying
storage path, not a requirement that the judging system provision a VM.

## Terminology

In this documentation, a **judge** is a human Hutter Prize official. Automated
components are called `judging_assistance.sh`, the judging system, the
orchestrator, or a worker. The documentation does not assign human decisions or
obligations to software.

## Submission boundary

The entrant directory contains a strict, declarative `entry.env`, the artifacts
it names, and the named source package. No executable name is inferred. In
particular, the orchestrator creates no program-name compatibility aliases.

For the normal self-extracting form, the roles are:

```text
declared source package -> build container -> COMPRESSOR
COMPRESSOR + enwik9      -> execution container -> ARCHIVE
ARCHIVE                  -> execution container -> DECOMPRESSED_OUTPUT
```

For the Relaxations form:

```text
declared source package -> build container -> COMPRESSOR + DECOMPRESSOR
COMPRESSOR + enwik9      -> execution container -> ARCHIVE data
DECOMPRESSOR + ARCHIVE   -> execution container -> DECOMPRESSED_OUTPUT
```

`entry.env` is beside the artifacts, not hidden inside the source package. It
is parsed as data and is never sourced as shell. Unknown keys, duplicate keys,
paths, and shell syntax are rejected, except that `ARCHIVE` may be the
restricted HTTPS transport URL documented above.

## Artifact handoff and runtime execution policy

Every system-initiated contestant executable invocation gets a newly created
Docker container. The container receives only the evaluated executable, its
declared argument vector, and the declared input artifact. It has no network,
no reference corpus, no source/build tree, and no other build outputs.

Each output artifact is copied back to the host judging environment. The
orchestrator checks that it is a regular file and records its size, SHA-256
digest, and type before another container can receive it. The trusted execution
monitor always traces the complete descendant tree. It runs as a non-dumpable
UID 0 supervisor and creates the entrant process as UID/GID 65532 after
dropping the entrant's capability bounding set. The formal default is the
`process-tree` policy specified in [RELAXATION.md](RELAXATION.md).

The entrant receives the container's genuine procfs, scoped by Docker's PID
namespace, so ordinary Linux interfaces such as `/proc/self/statm`,
`/proc/self/maps`, and `/proc/self/exe` retain their kernel semantics. Landlock
makes procfs read-only to the entrant and restricts filesystem access to the
working directory, procfs, the dynamic loader and libraries, `/bin/sh`, and
`/dev/null`. Kernel procfs permission checks prevent UID 65532 from opening the
trusted UID 0 supervisor's maps, executable, or file descriptors. Host
processes remain outside the container PID namespace. No contestant process
receives `CAP_SYS_ADMIN` or permission to mount a filesystem.

The `process-tree` policy permits later executable transitions without creating
new size or resource allowances. This accommodates packed and multi-stage
programs whose helpers are decoded or generated from already-counted phase
inputs. It does not make independently staged entrant files free: those remain
outside information and must be declared and counted. All descendants remain
in the original container and cgroup. The report records phase-input sizes and
hashes, execution events, and hashes of persistent runtime executables. The
`strict` policy remains available as a diagnostic override that rejects later
`execve`/`execveat` calls; failure only under `strict` is not a formal failure.

Source tar/ZIP extraction, `install.sh`, and `build.sh` are separate containers.
`install.sh` supplies both build dependencies and any shared libraries needed
when the submitted or rebuilt executables run. The orchestrator derives two
images from that one installation: an offline build image retaining the
installed tools, and a runtime image that starts again from the trusted common
image and adds only loader-visible files from the standard system library
trees to a dedicated runtime-library prefix. The execution monitor supplies
that prefix to the entrant's dynamic loader. Collection occurs in a fresh
trusted stage, not through utilities that `install.sh` could have replaced.
Thus an installation cannot replace the trusted worker scripts or execution
monitor. The monitor is statically linked so entrant-installed C libraries
cannot alter it. The same runtime image is used for submitted decompression,
rebuilt compression, and any required generated-archive decompression.

The source build returns only the executable role(s) declared in `entry.env`.
Other build outputs never enter a scored runtime.

Executable validation and staging is also a separate container stage:

- `FORMAT=executable` stages an ordinary executable unchanged.
- `FORMAT=upx` uses the repository-pinned UPX 5.1.1 to test and unpack a
  scratch copy of a pure UPX file.
- `FORMAT=upx-overlay` finds, tests, and unpacks a scratch copy of the UPX
  executable prefix without interpreting its appended data.

The scratch copy is discarded. A byte-identical copy of the original artifact
is returned to the host and evaluated before its separate execution container
is created. The exact submitted/built bytes are therefore both scored and
executed. This is required for self-extracting compressors that read their own
executable image when constructing an archive. The pinned UPX archive has SHA-256
`1ff660454227861e00772f743f66b900072116b9dc24f6ee28b97cce88a7828a`.

## Privilege and network phases

The common judging image may use the network while it is built. For entrant
code, only `install.sh` runs as root with network access, while constructing
the build and sanitized runtime dependency images described above. It receives
no source tree. All later entrant stages are offline. `build.sh` runs as
UID/GID 65532 in its own container; executable validation uses trusted
orchestration tools as UID/GID 65532; every compressor/decompressor runs
offline as UID/GID 65532 under the formal limits.

Entrant containers share the Docker daemon host's Linux kernel. Namespace and
capability restrictions therefore do not replace the hardened-kernel condition
stated at the beginning of this document.

## Resource accounting

The established execution environment has 16 GiB total RAM with no swap. The
10 GiB limit is evaluated against the greater of GNU `time`'s per-process peak
and a trusted monitor's sampled aggregate RSS across concurrent descendant
processes. An over-limit sample records a memory failure and notifies the
operator without killing the process tree. The execution cgroup's broader memory peak is also
retained as evidence; because that value includes filesystem cache, it is not
misreported as RSS. Temporary disk is limited to 100 GB. These are fixed
judging conditions; execution-environment RAM is not configurable. Human-readable
reports use byte-significant GiB for RAM, byte-significant decimal GB for
disk, and `HH:MM:SS` for durations. Insignificant trailing zeroes are omitted;
machine-readable evidence retains exact integer bytes and seconds. CPU
capacity, wall time, disk allocation, container inspection, logs, hashes, and
image IDs are retained under `Results/`.

Before a formal `judging_assistance.sh` workflow begins, the system runs its
trusted `storage-preflight.sh` on the selected work filesystem. It uses a
published `fio` profile to compare direct host access with the same file
through the assistant's bind-mounted Docker path. The retained report includes
raw JSON, filesystem/device and Docker storage-driver identity, and
host/container median and p99 latency ratios for 4 KiB direct random reads and
buffered mmap random access. This establishes the actual storage-path evidence
for the run; it is not a storage handicap or a claim that all container paths
perform identically.

The standalone `benchmark.sh` and `qualify-archive.sh` workflows perform the
same preflight by default. Parent workflows run it once at their outermost
level rather than repeating it for each child phase.

Crossing the wall-time allowance immediately records `FAIL_TIME` and prints a
notice to the operator, but does not terminate the compressor or decompressor.
The isolated process tree continues to completion so its behavior and resource
use remain observable. If a late compressor eventually creates its declared
archive, the system copies it to the requested output location and records it
as a retained, **unqualified** artifact; it is not scored or passed to the
decompression phase. Press Ctrl-C to stop the computation. Both workers print
the phase evidence directory before starting. Its `container.log` contains
the supervisor transcript, including the timeout notice **before it appears
on the terminal**. The entrant's own output is in `report/stdout.log` and
`report/stderr.log` during execution, alongside the execution events and
measurements collected so far. These are private host files, not Docker logs.

On completion or a handled interruption the worker places those report files
beside `container.log`. On interruption, `interruption.env` records the
worker exit status and signal; `container-exit-code` is written only when
Docker supplies a code. It is not the entrant's exit code. An interrupted
run may have no final GNU time measurement or verified output.
If the worker is killed before cleanup, the transcript and the files already
written under `report/` remain in Results. The container may still be running;
`container-id` identifies it. In that case reading protected reports may
require sudo. Keep enough space on the Results filesystem for the live logs.
A formal disk overrun likewise fails qualification without terminating the
process. If another burst of writes as large as one already observed between
samples could exhaust the over-limit job's work filesystem (or free space
cannot be measured), the host requests a
reversible Docker pause to protect storage. The notice gives the container ID
and resume command. A paused VM job still costs money. A compressor that exits
successfully after a resource violation can still return its unqualified archive.

Closing a terminal or losing an SSH connection is not a stop request. Ctrl-C
or explicitly sending TERM to the workflow stops it. The fixed 16 GiB cgroup
ceiling and sandbox restrictions still apply: the kernel can kill an
out-of-memory task, and the sandbox will not allow unsafe execution to proceed.

The proposed standard score is:

```text
S = bytes(COMPRESSOR) + bytes(generated ARCHIVE)
    + bytes(COMPRESSOR_ARGUMENTS)
```

For `ENTRY_FORMAT=separate-decompressor`:

```text
S = bytes(COMPRESSOR)
    + decompressor_multiplier * bytes(DECOMPRESSOR)
    + bytes(generated ARCHIVE)
    + declared argument bytes
```

The decompressor multiplier is 2, reduced to 1 when the rebuilt compressor and
decompressor are byte-identical, following the Relaxations. Command-line and
compilation-option accounting remains subject to human review; the automation
does not let an entrant declare its own score.

## Tests

```bash
./tests/test-terminology.sh
./tests/test-repository-safety.sh
./tests/test-host-security-preflight.sh
./tests/test-validate-executable.sh
./tests/test-example-entry.sh
./tests/test-entry-location.sh
./tests/test-qualification-os.sh
./tests/test-resource-units.sh
./tests/test-cold-cache.sh
./tests/test-docker-elevation.sh
./tests/test-docker-service.sh
./tests/test-dependency-runtime.sh
./tests/test-qualify-archive.sh
./tests/test-judging-assistance.sh
./tests/test-cloud-launch.sh
./tests/test-cloud-run-controls.sh
./tests/test-compression-only.sh
./tests/test-asset-cache.sh
```

The qualification-OS test verifies the allow-listed aliases, pinned image
references, manifest rejection, and parameterized Dockerfile stages. The
terminology test enforces the human/software distinction above. The
repository-safety test enforces the exclusion of repository-local `tmp/`
and `Entries/` content. The public fixture instead resides under `examples/`.
The test verifies that the push guard examines outgoing history, including
prohibited files deleted before the push. Repository
maintainers enable the tracked hooks once per clone with
`git config core.hooksPath .githooks`; the pre-push hook also preserves Git
LFS's normal upload check. The security-preflight test covers required
confinement failures, local-daemon
enforcement, and remapped and unremapped UID behavior. The executable-validation
test checks that pure and overlay UPX artifacts are inspected and then executed
byte-for-byte unchanged. The Example test checks that the successful fixture
remains purpose-built and uses portable baseline x86-64 compilation. The
resource-unit test enforces byte-significant GiB for RAM, byte-significant
decimal GB for disk, and `HH:MM:SS` durations in human-readable output. The
cold-cache test builds and exercises the trusted `mincore(2)` verifier and
checks the formal-run CLI invariants without evicting the development host's
cache. The Docker-elevation test verifies automatic qualification calibration,
re-execution through `sudo` when local Docker access requires it, and ownership
restoration. The dependency-runtime test verifies that an
`install.sh`-provided shared library is available to an entrant executable
while the trusted worker remains unchanged and its execution monitor remains
statically linked. The cloud-launch test uses simulated gcloud and tmux clients
to verify capacity fallback, fixed identity hardening, option forwarding,
manifest-driven source-only selection, and persistent scrollback without
creating billable infrastructure. The cloud-run-controls test exercises the
saved commands, per-launch result scoping, setup-failure recovery, portable
tool snapshots, and verified downloads without creating an instance. The
integration tests generate their own
small entries and alternate `entry.env` manifests under a temporary directory.
Those synthetic entries cover tar and ZIP source packages, both official entry
forms, parallel runs, memory/time/content failures, hidden build
helpers, unknown manifest fields, strict rejection of a nested executable
launch, and permitted descendant execution under the process-tree relaxation.
In particular, the CPU-bound failure crosses a one-second limit, receives the
non-terminating `FAIL_TIME` notification, and then exits on its own so the test
can verify that the worker allowed completion.

## Asset downloads and cache

Before building the common image, every build/run entry point automatically
checks a persistent, SHA-256-addressed asset cache. Existing complete files or
local `.git/lfs/objects` seed it without network access; subsequent checkouts
reuse the cached bytes after verifying both their pinned size and SHA-256.
Missing Linux tools are fetched directly from the
[Geekbench publisher](https://cdn.geekbench.com/Geekbench-5.5.1-Linux.tar.gz) and
the [UPX release](https://github.com/upx/upx/releases/tag/v5.1.1), never through
this repository's metered LFS endpoint. A publisher failure does not silently
fall back to Git LFS. Mac/Windows installers are not needed or downloaded.

The cache defaults to `$XDG_CACHE_HOME/hutter-prize/assets`, or
`~/.cache/hutter-prize/assets`; elevated runs use
`/var/cache/hutter-prize/assets`. It survives subsequent runs and Git checkouts
on that host. Deleting a cloud host also deletes its local cache, but its
replacement still downloads tools from the publishers rather than your LFS
allowance. No bucket, paid caching service or credentials are required.
`HP_ASSET_CACHE_DIR` selects another persistent/shared cache. To populate it
explicitly, without starting a judging run:

```bash
./fetch-assets.sh
```

Only selecting `examples/well-formed-entry/` (or explicitly using
`./fetch-assets.sh --include-example`) fetches the public procedural fixture.
That fixture has no publisher mirror: its first uncached fetch still consumes
Git LFS bandwidth, but an existing local copy is cached without downloading.
Contestant submissions, result trees and credentials are never added to this
cache. Concurrent fetches share a lock, and incomplete or unverified downloads
are never published as cache objects.

Keep GitHub's **Include Git LFS objects in archives** repository setting off
if distributing GitHub-generated source archives: those server-side downloads
are separate from the client-side cache. Explicit `git lfs pull --exclude=''`
and older repository revisions can also consume LFS bandwidth. These changes
neither erase historical LFS storage nor change your GitHub spending budget.

## Example fixture status

`examples/well-formed-entry` is a purpose-built procedural fixture with no code
or design derived from a Hutter Prize submission. It exists only to fill every
ordinary artifact slot and exercise the successful judging flow quickly. It is
not a location for contestant material.

The fixture consists of one statically linked, single-threaded, baseline
x86-64 executable. In compression mode it copies itself, appends a Zstandard
level-1 frame containing `enwik9`, and writes a fixed trailer. Running the
resulting `archive9` extracts that frame to `data9`. It launches no helper
executable. The build uses `-march=x86-64 -mtune=generic`, so the artifact does
not depend on build-host-specific Intel or AMD instructions.

The pinned Ubuntu 22.04 build produces a 1,618,304-byte compressor and a
359,695,801-byte archive. Including its 19-byte argument file gives a formal
standard size of 361,314,124 bytes, which is deliberately noncompetitive. In a
direct reference run over the full one-billion-byte `enwik9`, compression took
3.06 seconds and decompression took 1.18 seconds, with less than 0.004 GiB peak
RSS in either direction. Timings vary by host; their purpose here is to
establish that this fixture completes in seconds rather than days.
