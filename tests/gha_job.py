#!/usr/bin/env python3
"""Run the steps of a job of auto-build.yaml in the current directory, for the tests.

  gha_job.py <workflow as JSON> <job> < scenario.json

The `run` steps are executed as written, under their own conditions, with the
environment that the workflow declares, GITHUB_OUTPUT, RUNNER_TEMP and the variables
of the test. Of the actions, only the upload and the download of artifacts do
something: they copy files to and from the directory "artifacts" of the scenario.
The scenario holds:

  context    github, inputs and needs, as the expressions read them
  artifacts  the directory of the artifacts, kept from one attempt to the next
  temp       the temporary directory of the machine
  fail       the names of the actions that fail

Prints the result of the job, its outputs, the outcome of each step that ran and
what each action was given; the output of the steps goes to the standard error.
"""
import glob
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys

sys.dont_write_bytecode = True
from gha_expression import condition, render  # noqa: E402


def upload(options, artifacts):
    lines = [line.strip() for line in options["path"].splitlines() if line.strip()]
    left_out = {name for line in lines if line.startswith("!") for name in glob.glob(line[1:])}
    files = [name for line in lines if not line.startswith("!") for name in glob.glob(line)
             if name not in left_out and os.path.isfile(name)]
    if options.get("include-hidden-files") != "true":
        files = [name for name in files if not any(part.startswith(".") for part in pathlib.Path(name).parts)]
    if not files:
        return options.get("if-no-files-found") != "error"
    target = artifacts / options["name"]
    if target.exists():
        if options.get("overwrite") != "true":
            print(f"artifact {options['name']} exists already", file=sys.stderr)
            return False
        shutil.rmtree(target)
    target.mkdir(parents=True)
    for name in files:
        shutil.copy(name, target)
    return True


def download(options, artifacts):
    source = artifacts / options["name"]
    if not source.is_dir():
        print(f"artifact {options['name']} not found", file=sys.stderr)
        return False
    shutil.copytree(source, options["path"], dirs_exist_ok=True)
    return True


def outputs_of(path):
    found, lines = {}, iter(path.read_text().splitlines())
    for line in lines:
        several = re.fullmatch(r"([\w-]+)<<(.+)", line)
        if several:
            found[several[1]] = "\n".join(iter(lambda: next(lines), several[2]))
        elif "=" in line:
            name, value = line.split("=", 1)
            found[name] = value
        else:
            raise SystemExit(f"unsupported step output: {line}")
    return found


def main():
    workflow, job_name = json.loads(pathlib.Path(sys.argv[1]).read_text()), sys.argv[2]
    scenario, job = json.load(sys.stdin), workflow["jobs"][sys.argv[2]]
    context = {**scenario["context"], "env": {}, "steps": {}, "status": "success",
               "runner": {"temp": scenario["temp"]}}
    artifacts = pathlib.Path(scenario["artifacts"])

    def environment(declared):
        return {name: render(str(value).lower() if isinstance(value, bool) else str(value), context)
                for name, value in (declared or {}).items()}

    for level in (workflow, job):
        context["env"].update(environment(level.get("env")))
    outcomes, received = {}, {}
    for position, step in enumerate(job["steps"]):
        name = step.get("name", f"step {position}")
        outcome, outputs = "skipped", {}
        step_env = environment(step.get("env"))
        if condition(str(step.get("if", "")), context):
            print(f"== {name}", file=sys.stderr, flush=True)
            if "run" in step:
                written = pathlib.Path(scenario["temp"]) / "step-output"
                written.write_text("")
                # GitHub adds pipefail only to a step that names its shell.
                options = ["-eo", "pipefail"] if step.get("shell") == "bash" else ["-e"]
                done = subprocess.run(["bash", *options, "-c", render(step["run"], context)], stdout=sys.stderr,
                                      env={**os.environ, **context["env"], **step_env, "GITHUB_OUTPUT": str(written),
                                           "RUNNER_TEMP": scenario["temp"]})
                worked, outputs = done.returncode == 0, outputs_of(written)
            else:
                action = step["uses"].split("@")[0]
                given = {key: str(value).lower() if isinstance(value, bool) else render(str(value), context)
                         for key, value in step.get("with", {}).items()}
                received[name] = given
                worked = name not in scenario.get("fail", [])
                if worked and action == "actions/upload-artifact":
                    worked = upload(given, artifacts)
                elif worked and action == "actions/download-artifact":
                    worked = download(given, artifacts)
            outcome = "success" if worked else "failure"
            if not worked and not step.get("continue-on-error"):
                context["status"] = "failure"
            outcomes[name] = outcome
        if "id" in step:
            context["steps"][step["id"]] = {"outcome": outcome, "outputs": outputs}
    print(json.dumps({"job": job_name, "result": context["status"],
                      "outputs": environment(job.get("outputs")), "steps": outcomes, "given": received}))


main()
