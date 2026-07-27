#!/usr/bin/env bash
# Dispatch ONE short-read-mngs test sample end-to-end against a running env, to exercise the SFN + Batch
# pipeline. Uses the idseq_bench_3 test reads (~9.7k reads). Runs the app's own dispatch path
# (Sample#kickoff_pipeline -> SfnPipelineDispatchService) via rails-runner inside a web pod.
#
# PREREQS (this script sets/uploads what it can; the rest come from provision + dataload):
#   - workflows stack applied (SFN idseq-swipe-<env>-short-read-mngs-wdl exists) + WDLs uploaded
#     (upload-wdls.sh) + app_config sfn_mngs_arn set by db:seed.
#   - reference data readable (seqtoid-public-references) + a registered AlignmentConfig + HostGenome
#     rows (from db:seed / alignment_config_register). ** VERIFY these at runtime -- most likely to need
#     tuning; see the NOTE at the end. **
#
# Env overrides: AWS_PROFILE(idseq-support) AWS_REGION(us-west-2) NAME_PREFIX(seqtoid) ENVIRONMENT(sandbox)
#   NS(seqtoid-<env>) CHAMBER(<prefix>-<env>-web) WDL_VERSION(8.3.11) WF_REPO(../../../seqtoid-workflows)
set -euo pipefail

TOOLS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WF_REPO="${WF_REPO:-$(cd "${TOOLS_DIR}/../../.." && pwd)/seqtoid-workflows}"
export AWS_PROFILE="${AWS_PROFILE:-idseq-support}"
export AWS_REGION="${AWS_REGION:-us-west-2}"
NAME_PREFIX="${NAME_PREFIX:-seqtoid}"; ENVIRONMENT="${ENVIRONMENT:-sandbox}"
NS="${NS:-${NAME_PREFIX}-${ENVIRONMENT}}"
CHAMBER="${CHAMBER:-${NAME_PREFIX}-${ENVIRONMENT}-web}"
WDL_VERSION="${WDL_VERSION:-8.3.11}"
SAMPLES_BUCKET="${SAMPLES_BUCKET:-${NAME_PREFIX}-${ENVIRONMENT}-samples}"
TESTDIR="$WF_REPO/workflows/short-read-mngs/test"
R1="$TESTDIR/norg_6__nacc_27__uniform_weight_per_organism__hiseq_reads__v6__R1.fastq.gz"
R2="$TESTDIR/norg_6__nacc_27__uniform_weight_per_organism__hiseq_reads__v6__R2.fastq.gz"
S3PREFIX="test-samples/idseq_bench_3"

command -v kubectl >/dev/null || { echo "kubectl required"; exit 1; }
[ -f "$R1" ] && [ -f "$R2" ] || { echo "test reads not found under $TESTDIR"; exit 1; }

echo "== 1. upload the test reads to the samples bucket =="
aws s3 cp "$R1" "s3://${SAMPLES_BUCKET}/${S3PREFIX}/idseq_bench_3_R1.fastq.gz" --only-show-errors
aws s3 cp "$R2" "s3://${SAMPLES_BUCKET}/${S3PREFIX}/idseq_bench_3_R2.fastq.gz" --only-show-errors

echo "== 2. pick a running web pod =="
POD="$(kubectl -n "$NS" get pods -l 'app.kubernetes.io/component=web' -o name 2>/dev/null | head -1)"
[ -n "$POD" ] || POD="$(kubectl -n "$NS" get pods --no-headers 2>/dev/null | grep -E 'seqtoid-web-[0-9a-f]{7,}-' | grep -vE 'resque|shoryuken|migrate|taxon' | awk '{print $1}' | head -1 | sed 's|^|pod/|')"
[ -n "$POD" ] || { echo "REAL FAILURE: no web pod in $NS"; exit 1; }
echo "   $POD"

echo "== 3. set the workflow version + create + dispatch the sample (rails-runner in the pod) =="
read -r -d '' RUBY <<RUBY || true
version = "${WDL_VERSION}"
AppConfigHelper.set_workflow_version("short-read-mngs", version)
puts "sfn_mngs_arn = " + (AppConfig.find_by(key: "sfn_mngs_arn")&.value.to_s)
puts "alignment_config = " + (AlignmentConfig.first&.name.to_s.presence || "MISSING -- register one (alignment_config_register)")
user = User.first || User.create!(email: "sandbox-test@seqtoid.org", name: "Sandbox Test", role: 1)
project = Project.find_or_create_by!(name: "CZID Sandbox Test") { |p| p.creator = user; p.users = [user] }
hg = HostGenome.find_by(name: "ERCC Only") || HostGenome.find_by(name: "Human") || HostGenome.first
s3 = "s3://" + ENV["SAMPLES_BUCKET_NAME"].to_s + "/${S3PREFIX}"
sample = Sample.new(project: project, user: user, name: "idseq-bench-3-#{Time.now.to_i}", host_genome: hg, status: Sample::STATUS_CREATED)
sample.input_files.new(name: "idseq_bench_3_R1.fastq.gz", source: s3 + "/idseq_bench_3_R1.fastq.gz", source_type: "s3", upload_client: "cli", file_type: InputFile::FILE_TYPE_FASTQ)
sample.input_files.new(name: "idseq_bench_3_R2.fastq.gz", source: s3 + "/idseq_bench_3_R2.fastq.gz", source_type: "s3", upload_client: "cli", file_type: InputFile::FILE_TYPE_FASTQ)
sample.save!
sample.kickoff_pipeline
pr = sample.pipeline_runs.last
puts "DISPATCHED sample=#{sample.id} pipeline_run=#{pr&.id} sfn=#{pr&.sfn_execution_arn}"
RUBY
kubectl -n "$NS" exec "$POD" -c rails -- bash -lc "chamber exec ${CHAMBER} -- bin/rails runner '${RUBY}'" || {
  echo "REAL FAILURE: dispatch rails-runner errored (expected on first try -- see NOTE)."; exit 1; }

echo
echo "== OK: dispatched. Watch the SFN execution + Batch jobs: =="
echo "   aws stepfunctions list-executions --state-machine-arn arn:aws:states:${AWS_REGION}:<acct>:stateMachine:idseq-swipe-${ENVIRONMENT}-short-read-mngs-wdl"
echo "   aws batch list-jobs --job-queue idseq-swipe-${ENVIRONMENT}-... "
echo
echo "NOTE: the Sample-creation attributes (input_files, host_genome name, nucleotide_type/metadata) +"
echo "      the AlignmentConfig (nt/nr/lineage paths in seqtoid-public-references) are the parts most"
echo "      likely to need tuning -- verify AlignmentConfig.first exists and points at readable keys."
