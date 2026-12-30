# bsv-pipeline: An End-to-End Pipeline for Splice-Peptide Evidence

bsv-pipeline integrates transcriptomic and proteomic analysis into a single,
resumable workflow: alternative splicing events are quantified with rMATS,
annotated at the protein level with BioSpliceView, and the resulting
splice-derived protein sequences are interrogated for peptide evidence by
DIA-NN mass-spectrometry search.

```
FASTQ/BAM → rMATS → BioSpliceView → search DB → DIA-NN → peptide summary
```

## Repository layout

| Path | Purpose |
|---|---|
| `run_pipeline.sh` | Five-stage driver; resumable in place, colored per-stage output (`NO_COLOR=1` disables color, `NO_UNICODE=1` forces ASCII) |
| `template/` | Configuration templates: `full.conf` (Stages 1–5) and `splicing.conf` (Stages 1–2 only) |
| `scripts/build_star_index.sh` | STAR genome index construction (~30 GB per organism; invoked automatically when absent) |
| `scripts/merge_db.py` | Merges the background proteome with splice-derived sequences into a combined search database, with per-event annotation |
| `scripts/summarize_splice_peptides.py` | Maps DIA-NN identifications back to their splicing events and performs between-group comparison |
| `scripts/fetch_background_fasta.sh` | Retrieves the background proteome from the project mirror (gzip handled automatically) |
| `scripts/install_diann.sh` | Installs the pinned DIA-NN release (invoked automatically when absent) |
| `environment.yml`, `requirements.txt` | Conda environment and Python dependencies (rMATS via Bioconda) |
| `Dockerfile` | Container image build; DIA-NN is provisioned at runtime rather than baked in |
| `scripts/install_bsv.sh` | Installs the pinned BioSpliceView release into the environment (invoked automatically when absent; GitHub primary, project mirror backup, offline drop-in) |
| `scripts/fetch_url.sh`, `scripts/install_dotnet.sh` | Dual-source downloader with resume; .NET 8 runtime installer for reading Thermo `.raw` files |
| `scripts/bsvterm.py` | Shared terminal-style output helpers (tags, colors) used by the Python scripts |
| `dev/` | Not part of the release: internal development notes (`HANDOVER.md`) and a working configuration sample (`pipeline.conf`). Safe to omit when deploying |

## Installation

The pipeline requires Bash, conda (or Mamba), and either `curl`, `wget`, or
Python 3 for downloads. All analytical software is pinned to specific
versions to guarantee reproducibility:

```bash
conda env create -f environment.yml
conda activate bsv-pipeline
```

This installs rMATS 4.3.0 (which includes STAR 2.7.10b) and the Python
dependencies. BioSpliceView, DIA-NN 2.6.1, the background proteome, and
the STAR genome index are provisioned automatically on first use and
cached in the work directory; for offline machines BioSpliceView can be
pre-placed at `<work_dir>/ref/biospliceview.tar.gz` (see "Tool
provisioning"). `conda env create` never touches GitHub. If PyPI is slow
on the target machine, point pip at a mirror before creating the
environment: `export PIP_INDEX_URL=https://pypi.tuna.tsinghua.edu.cn/simple`.

A Docker image is provided as an alternative:

```bash
docker build -t bsv-pipeline:1.1.0 .
```

## Data preparation

Before running the pipeline, prepare the following inputs:

1. Transcriptome data: paired-end FASTQ files for both condition groups
   (the example RNA sequencing dataset is available from GEO under
   accession GSE264294), placed in `fastq_dir` and named with the group
   prefixes (see "Transcriptome sample grouping" below).
2. Proteome data: mass-spectrometry acquisitions (Bruker `.d` or Thermo
   `.raw`) from matching conditions (the example proteome dataset is
   available from ProteomeXchange under accession PXD051806), placed in
   `ms_dir`; required for `mode=full` only, splicing mode needs none.
3. Genome reference: the genome FASTA (`genome_fa`) and a matched
   annotation GTF (`gtf`), both from the same species and genome build as
   the background proteome.

## Quick start

Copy the configuration template matching the desired scope, adjust the paths,
and run the pipeline:

```bash
cp template/full.conf pipeline.conf     # splicing-only analysis: template/splicing.conf
bash run_pipeline.sh pipeline.conf
```

Results are written to `<work_dir>/jobs/<job_id>/final/`, with
`<job_id>_peptide_summary.xlsx` as the principal deliverable. Interrupted or
parameter-modified runs resume from the work directory: every stage records
a fingerprint of exactly the parameters and inputs its outputs depend on
(the STAR index additionally validates `sjdbOverhang` against
`read_length` and the genome/GTF identity), and freshness checks cascade:
any change that can affect results reruns the affected stage and everything
downstream of it. Pure performance knobs (`threads`, `dl_rate_limit`,
`status_cols`) do not trigger reruns since they cannot change results.

An equivalent Docker invocation:

```bash
docker run --rm -v /data:/data bsv-pipeline:1.1.0 /data/pipeline.conf
```

## Tool provisioning

Each external tool is resolved in a fixed order: an explicit path in the
configuration takes precedence; otherwise the tool is located in the active
conda environment and on `PATH`; failing that, it is provisioned
automatically.

Tools already installed on the system are declared in the
"already-installed software" section of the configuration; the pipeline
uses those binaries as-is and will not download or install anything for them:

```ini
rmats_py=/home/user/envs/bsv-pipeline/bin/rmats.py
star_bin=/home/user/envs/bsv-pipeline/bin/STAR
diann_bin=/home/user/diann/diann-linux
```

Without a configured path, missing components are fetched and installed
automatically:

| Component | Automatic provisioning |
|---|---|
| DIA-NN 2.6.1 | Downloaded to `<work_dir>/ref/diann/` during Stage 0, after the proteome fetch and in parallel with index construction and alignment; reused by subsequent runs |
| .NET runtime | Needed only for Thermo `.raw` files (Bruker `.d` files do not require it). Checked at Stage 0: an existing `dotnet` that serves version 8.0.17 or later is accepted, otherwise the runtime is installed into the conda environment, or into `<work_dir>/ref/dotnet/` when that is not writable. An archive placed at `<work_dir>/ref/dotnet-runtime.tar.gz` is installed offline. Details under ".NET runtime check" below |
| STAR and rMATS | Provided by the conda environment; the STAR version is verified at startup (2.7.10b is fixed internally and is not a user setting) |
| BioSpliceView | Provisioned into the conda environment on first run when missing: GitHub tag primary, `www.spliceview.cn/static/files/` mirror backup, or the offline drop-in `<work_dir>/ref/biospliceview.tar.gz`; pinned by `bsv_version` (1.1.1). `conda env create` itself never touches GitHub |
| Background proteome | Downloaded from the project mirror (mouse: 17,283 reviewed entries; human: 20,431) to `<work_dir>/ref/uniprot_<species>.fasta` |

## Transcriptome sample grouping

Group names serve as filename prefixes within `fastq_dir`. Given
`group1=WT`, `group2=KO`, and `fastq_dir=/data/fastq`, the pipeline scans
`/data/fastq/WT-*` and `/data/fastq/KO-*`:

| Files in `fastq_dir` | Interpretation |
|---|---|
| `WT-01_R1.fq.gz` with `WT-01_R2.fq.gz` | WT replicate 1, paired end |
| `WT-02.R1.fq.gz` with `WT-02.R2.fq.gz` | WT replicate 2 (dot-separated naming is equally accepted) |
| `KO-1_1.fq.gz` with `KO-1_2.fq.gz` | KO replicate 1 (`_1`/`_2` naming is accepted) |
| `sample1_R1.fq.gz` (no group prefix) | Not collected; the prefix must match a group name |

Mate pairing is resolved automatically for the common naming conventions
(`_R1`/`_R2`, `.R1`/`.R2`, `_1.`/`.2.`, and variants). Discovered pairs are
listed at Stage 0 for verification; an unpaired R1 aborts the run.
Alternatively, explicit comma-separated `R1:R2` lists may be supplied via
`group1_samples` / `group2_samples`, which take precedence over prefix
discovery.

**Read-length detection and adapter check.** Stage 0 samples the first
10,000 records of one FASTQ per group to auto-detect the read length
(which sets the rMATS `readLength` and the STAR index overhang) and to
screen for TruSeq/Nextera adapter or polyA/polyG contamination, warning
above 5% so the data can be pre-trimmed with fastp/cutadapt.

**.NET runtime check.** DIA-NN reads Thermo `.raw` files through the .NET
runtime and refuses one older than 8.0.17. When `.raw` files are among the
MS inputs, Stage 0 accepts an existing `dotnet` that serves this version
(any newer 8.0 patch counts; an older one is reported together with its
version) and otherwise installs the latest 8.0 release: the version is
resolved from two release feeds, with a built-in version as the last
resort, and the archive is downloaded from two independent hosts through
the pipeline's own downloader, resumable. A failure at Stage 0 is a
warning that lists the recovery steps, since the RNA-seq stages do not
need .NET; Stage 4 checks again before the search and stops there if the
runtime is still missing. On a machine that cannot reach Microsoft's
download hosts, fetch `dotnet-runtime-8.0-linux-x64.tar.gz` on any
machine with internet access and place it at
`<work_dir>/ref/dotnet-runtime.tar.gz`; it is then installed as-is
without network access, and finished stages are reused. The runtime is
exposed to DIA-NN in two ways: `DOTNET_ROOT` is exported as the directory
that hosts it (pointing it at the bare `dotnet` binary or leaving it
unset produces `hostfxr init failed: 0x80008096`), and that directory is
added to `PATH` plus linked into the conda environment's `bin`, because
DIA-NN also executes the `dotnet` binary for its `.raw` reader; a runtime
that is only found beside the environment, not on `PATH`, does not reach
DIA-NN ("cannot read .raw files"). The variable is also stored in the
conda environment for manual DIA-NN runs. When the search fails with
`.raw` inputs, or DIA-NN reports it cannot read them (2.6.1 then exits 0
and still prints "Finished"), a clean runtime is installed and the search
is retried once.

## Status line and progress

While a heavy tool runs, one status line is redrawn in place on the
terminal (it never enters the log file):

```
⠸ [#####....] 1/5 | [#######.......] 50% mapping 3/6: KO-1 | 12.4M reads, pass 1/2 | total 1h03m
```

Without a terminal the same line is logged once per heartbeat interval,
with everything there is room for: `... | total 1h03m | stage 4m12s | CPU 6.4/32 cores | 12G`.

(In Windows Terminal, or with `UNICODE_FANCY=1`, the bars use block glyphs and the separator is a middle dot; `NO_UNICODE=1` keeps the line pure ASCII.)

The first bar is the whole run: completed stages plus the progress of the
current stage, so it agrees with the stage banner and reaches full exactly
when the run ends. The second bar is the current sub-step, labelled with
the step the tool is working on right now. Every number is read from what
the tool itself reports; a tool that reports no denominator gets the name
of its current step, not a percentage. While the last unit is still being
written, a full bar is marked `(wrapping up)` so it never looks finished
early.

| Step | What is counted | Where it is read from |
|---|---|---|
| STAR index (Stage 0) | 5 phases: genome, suffix array (with finished chunks), packing + index, GTF + junctions, writing the index | STAR's console messages; `SA_<n>` chunk files against the chunk total in `Log.out` |
| rMATS (Stage 1) | 1 unit per sample, 6 post-mapping steps, 5 event types | a sample is done when its final `Log.final.out` exists (the first pass of STAR's two-pass mode leaves one earlier, which does not count); the six step-timing lines rMATS prints; the `*.MATS.JC.txt` files |
| BioSpliceView (Stage 2) | GTF index, 5 event types, Excel workbook | its own `k/n annotated` lines and section rules (a type with no significant events is skipped and counts as done) |
| DIA-NN 4a | nothing (no denominator is reported) | the step DIA-NN last announced |
| DIA-NN 4b | 1 unit per file, plus the cross-run step | `Loading run`, the per-file sub-step lines, `File #k/N` (a file counts only when DIA-NN itself reports it complete) |
| DIA-NN download | transfer percentage | `fetch_url.sh` |

While a sample is being mapped, the live detail (reads processed and the
current pass) comes from STAR's `Log.progress.out` inside the rMATS temp
folder, because rMATS-turbo captures each sample's STAR output and
prints it only after the sample has finished.

The line never grows beyond the width of the stage boxes (102 columns at
most), so that it can always be redrawn in place. When it does not fit,
it gives up, in order, the watched directory size, the CPU load, the
stage name in the first bar (the banner above already names it), the
stage clock and the live detail; a narrow terminal then gets a shorter
sub-step bar before the step label is cut. Both bars, the step label and
the total time always stay.

## Work directory

All shared resources and per-job products are organized under `work_dir`.
Every run inspects this directory first and reuses whatever is present:

```
work_dir/
├── ref/                          shared cache (reused across jobs)
│   ├── uniprot_mouse.fasta       background proteome (downloaded if absent)
│   ├── diann/                    DIA-NN installation (auto-provisioned)
│   ├── dotnet/                   .NET runtime for Thermo .raw files (only
│   │                             when the conda environment is not writable)
│   ├── dotnet-runtime.tar.gz     optional offline .NET runtime archive
│   └── star_index/               STAR genome index (~30 GB, built if absent)
├── jobs/
│   └── <job_id>/                 per-job products
│       ├── 01_rmats/ ... 05_summary/
│       └── final/                final deliverables
└── logs/                         run logs (ANSI codes stripped)
```

## Output structure

```
jobs/<job_id>/
├── 01_rmats/                     rMATS event tables and sample lists
├── 02_biospliceview/Job_<id>/    BioSpliceView annotation output
├── 03_search_db/
│   ├── <job_id>_combined_search_db.fasta
│   └── <job_id>_event_annotation.tsv
├── 04_diann/
│   ├── <job_id>_predicted_library.predicted.speclib
│   ├── <job_id>_report.parquet
│   └── <job_id>_report.pr_matrix.tsv
├── 05_summary/
│   └── <job_id>_peptide_summary.xlsx
└── final/                        consolidated deliverables
```

## DIA-NN configuration

Stage 4 executes two DIA-NN commands: spectral-library prediction (4a) and
database search (4b). All tuning options are collected in a single
configuration string that is passed verbatim to both commands; the pipeline
appends the file-managing arguments (`--fasta`, `--lib`, `--f`,
`--out-lib`, `--out`) itself:

```ini
diann_params="--threads 16 --verbose 1 --qvalue 0.01 --semi --rt-profiling --direct-quant --ids-to-names --min-pep-len 7 --max-pep-len 30 --min-pr-mz 300 --max-pr-mz 1800 --min-pr-charge 1 --max-pr-charge 4 --min-fr-mz 200 --max-fr-mz 1800 --cut K*,R* --missed-cleavages 1 --unimod4 --met-excision"
```

For DDA acquisitions, append `--dda`. The search pass additionally
receives `--matrices` (unless already present in the string); without it
DIA-NN does not produce the `report.pr_matrix.tsv` the summary stage
requires. This flag enables the
DDA-identification-aided workflow, in which `--f` inputs are interpreted as
DDA runs; DIA runs are then supplied via `--f-dia` by listing them in
`group1_dia_ms_files` / `group2_dia_ms_files` (the pipeline emits the flag
itself; these lists are never auto-discovered from `ms_dir`), and DDA-only
analyses receive a "no DIA data files provided" notice, which is
informational. For quantitative timsTOF data, DIA-NN recommends additionally
`--reanalyse` (match-between-runs) together with fixed mass accuracies of
10–15 ppm (`--mass-acc-ms1`, `--mass-acc`). All of these are search-only
options: they are applied to 4b only, while library generation (4a) runs
with the library-relevant subset (`--threads --verbose --met-excision
--min-pep-len --max-pep-len --min-pr-mz --max-pr-mz --min-pr-charge
--max-pr-charge --cut --missed-cleavages --unimod4`). Passing the search-
only flags to 4a is at best redundant and at worst pathological (with
`--semi` the in-silico digest balloons, stretching 4a from minutes to
hours). To set the 4a flags directly, use `diann_lib_params`; that string
is passed verbatim to the library pass instead of the auto-derived subset
(the pipeline still appends `--fasta`, `--out-lib` and the core library
flags `--fasta-search --gen-spec-lib --predictor`; include `--threads`
yourself). Changing it reruns 4a on resume; unset keeps the
auto-derivation. Note that MBR requires at least two input files; with a
single acquisition DIA-NN reports "MBR turned off".

Each assembled command is echoed as a `cmd:` line before execution, so the
effective DIA-NN invocation is fully transparent. During 4b the status
line follows what DIA-NN itself reports (see "Status line and progress"):
`File #k/N` starts file k, a file counts as done when its quantification
is saved (the `Quantification information saved to ...` line), the label
names the file being processed and the step DIA-NN is applying to it
(pre-processing, calibration, main search, quantification), and the
cross-run analysis that follows the last file is a unit of its own, so
the bar does not sit at 100% while DIA-NN is still normalising and
writing the reports. During 4a, which reports no denominator, the status
line names the current step (in silico digest, predicting spectra and
IMs) instead of showing a percentage.

If a raw file crashes DIA-NN mid-run (a corrupt or truncated acquisition
shows up as impossible m/z values followed by an abort), the search is
retried without that file after a loud warning naming it, so one broken
file does not sink the whole comparison. The exclusion is remembered in
`.skipped_ms` inside the job's `04_diann` folder and applied, with the
same warning, on every later run; repair the file, delete that marker
file, and rerun to give it another chance. A .NET failure of the `.raw`
reader is handled separately: a clean runtime is installed and the search
retried once.

## Version pinning

| Software | Version |
|---|---|
| rMATS-turbo | 4.3.0 |
| STAR | 2.7.10b |
| DIA-NN | 2.6.1 |
| BioSpliceView | 1.1.1 |

rMATS and STAR are pinned in `environment.yml` and the `Dockerfile`;
DIA-NN and BioSpliceView are pinned internally (`diann_version`,
`bsv_version`). BioSpliceView is overridden with the `bsv_version` config
key, DIA-NN and BioSpliceView sources with `DIANN_URL_*` / `BSV_URL_*`
environment variables; none of them should be upgraded silently.

## Parameters

All parameters are set in the configuration file; anything not listed falls
back to a built-in default.

| Key | Stage | Description | Default |
|---|---|---|---|
| `mode` | all | `splicing` (Stages 1–2) or `full` (Stages 1–5); the `PIPELINE_MODE` environment variable takes precedence | `splicing` |
| `work_dir` | all | output root; holds `ref/`, `jobs/`, `logs/` | none |
| `gtf` / `genome_fa` | 1–3 | reference annotation and genome; one genome build throughout | none |
| `fastq_dir` | 1 | FASTQ directory; samples are paired by `<group>` prefix | none |
| `group1` / `group2` | 1, 4, 5 | group names, used as sample filename prefixes | none |
| `group1_samples` / `group2_samples` | 1 | explicit `R1:R2` lists; override prefix discovery | auto |
| `threads` / `job_id` | all | worker threads (rMATS, the STAR index build and the default `diann_params` string) / output prefix (letters, digits, dot, dash, underscore) | 16 / none |
| `read_type` / `read_length` | 1 | rMATS library type and read length (`auto` detects it from the FASTQ files; an explicit value is cross-checked against the data) | `paired` / `auto` |
| `fdr` / `psi` / `minjc` | 2 | BioSpliceView event filters | 0.05 / 0.05 / 10 |
| `species` | 3 | background proteome species (`mouse` or `human`) | none |
| `uniprot_fasta` | 3 | explicit background FASTA; overrides `species` | none |
| `min_aa` | 3 | minimum splice-protein length in amino acids | 10 |
| `bsv_sheet` | 3 | BioSpliceView results sheet consumed by Stage 3 | `All_Significant` |
| `bsv_version` | 0 | BioSpliceView release provisioned when the environment has none (GitHub tag); sources are the same as the Dockerfile's (GitHub primary, project mirror backup, offline drop-in tarball) | 1.1.1 |
| `ms_dir` | 4 | directory of MS raw files (`.d` / `.raw`) | none |
| `group1_ms_files` / `group2_ms_files` | 4 | explicit MS file lists; override all automatic grouping | auto |
| `ms_group1_key` / `ms_group2_key` | 4 | filename token marking each group's MS files (a whole underscore-separated part of the name, case-insensitive), e.g. `Ctrl` / `HMGB1` for `..._Ctrl_B1_Poly.raw` / `..._HMGB1_B2_Poly2.raw`; a file carrying neither token stops the run | none |
| `group1_dia_ms_files` / `group2_dia_ms_files` | 4 | explicit DIA file lists for the DDA-aided workflow (passed as `--f-dia`); require `--dda` in `diann_params`; never auto-discovered and excluded from the DDA set | none |
| `diann_bin` | 4 | DIA-NN binary (auto-installed when unset; version pinned internally at 2.6.1) | 2.6.1 |
| `diann_params` | 4 | DIA-NN tuning flags, passed verbatim to both commands | built-in defaults |
| `diann_lib_params` | 4 | explicit library-pass (4a) flags, used verbatim; unset = auto-derived from `diann_params` | auto |
| `p_cutoff` | 5 | nominal p-value threshold for the summary | 0.05 |
| `dl_rate_limit` | all | per-transfer download rate cap (internal default: 2 MB/s; override when needed) | `2m` |
| `rmats_py` / `star_bin` | 0 | explicit tool paths; environment and `PATH` fallbacks apply (`diann_bin` likewise in the already-installed section) | auto |
| `star_index` | 0 | existing STAR index to reuse instead of building | auto |
| `status_cols` | all | status-line width cap, for terminals reporting more columns than they render | auto |

## Consistency requirements

1. **A single genome build throughout.** The rMATS GTF, the BioSpliceView
   genome FASTA and GTF, and the background proteome must originate from the
   same species and genome assembly; a mismatched GTF silently degrades
   `Match_Status` toward PARTIAL/ANCHOR_ONLY.
2. **Mass-spectrometry files need no naming convention.** With `ms_dir` set,
   every `.d`/`.raw` file found is used as-is. Grouping, by precedence:
   explicit `group1_ms_files` / `group2_ms_files`; `ms_group1_key` /
   `ms_group2_key`, for data whose filenames carry one token per group but
   not the group names themselves (`..._Ctrl_B1_Poly.raw` vs
   `..._HMGB1_B2_Poly2.raw` with keys `Ctrl` / `HMGB1`; a file carrying
   neither token stops the run instead of being misassigned); the group
   names as filename prefixes; otherwise the sorted file list is split
   positionally (the first N1 files go to group1, the rest to group2,
   where N1/N2 are the groups' FASTQ replicate counts).
   Files listed in `group1_dia_ms_files` / `group2_dia_ms_files` (DDA-aided
   mode) are excluded from this set and enter the search via `--f-dia`
   instead.
   Every assignment is printed at Stage 0 with a per-file mapping, so it can
   be verified at a glance. `report.pr_matrix.tsv` columns carry
   the original file names and are matched automatically at Stage 5.

## Statistical notes

The summary stage applies nominal (uncorrected) two-sided Welch t-tests with
pairwise exclusion of missing values; the `log2FC` columns are
log2(group2/group1), i.e. positive means higher abundance in group 2, and a
Benjamini-Hochberg adjusted column (`p_adj_BH`) is provided for reference
while candidate selection keeps the nominal cutoff. A single-group
detection (all replicates of one group, none of the other) is flagged with
a placeholder p-value of 1e-10 and an infinite log2FC signed toward the
detecting group (`Detection_Pattern=Single_group_all`). The resulting
`*_peptide_summary.xlsx` is intended as an exploratory candidate screen;
candidate splice peptides warrant targeted mass spectrometry or synthetic
peptide validation.
