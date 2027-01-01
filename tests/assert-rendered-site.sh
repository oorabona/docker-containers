#!/usr/bin/env bash

set -euo pipefail

REQUIRED_SENTENCE='The build does not fail when findings are detected; it surfaces the total reported count for the operator to triage.'
REJECTED_VISIBLE_PHRASE='CVEs are detected'
REJECTED_SHORT_PHRASE='it surfaces the count for the operator to triage'

WITH_CONTAINERS=false
case $# in
  1)
    SITE_DIR=$1
    ;;
  2)
    if [[ $1 != --with-containers ]]; then
      echo "usage: $0 [--with-containers] <rendered-site-directory>" >&2
      exit 2
    fi
    WITH_CONTAINERS=true
    SITE_DIR=$2
    ;;
  *)
    echo "usage: $0 [--with-containers] <rendered-site-directory>" >&2
    echo "default: checks verify-page panels, supported top-level FAQPage JSON-LD roots, the Trivy anchor, and raw Liquid in index.html and verify-images/index.html; nested and context-aliased JSON-LD nodes are outside inspection. Extracted text excludes comments and script, style, template, and noscript contents, collapses whitespace, and concatenates document-order text nodes without element separators. It models neither CSS nor runtime JavaScript, so elements hidden by a stylesheet or by script are read." >&2
    echo "--with-containers: additionally checks the confirmed sslh dashboard pull command, postgres and sslh container-page variants-table and raw-Liquid claims" >&2
    exit 2
    ;;
esac

PAGE="${SITE_DIR}/verify-images/index.html"
EXTRACTOR="$(dirname "$0")/rendered-html.py"

fail() {
  echo "FAIL: ${PAGE}: $1" >&2
  exit 1
}

classify_absent_grep_status() {
  local status=$1
  local searched=$2
  local claim=$3

  case ${status} in
    0) fail "${claim}: ${searched}" ;;
    1) ;;
    *) fail "could not search ${searched} for ${claim}; grep exited ${status}" ;;
  esac
}

assert_token_absent() {
  local file=$1
  local pattern=$2
  local claim=$3
  local status

  if grep -E -- "${pattern}" "${file}" >/dev/null; then
    classify_absent_grep_status 0 "${file}" "${claim}"
  else
    status=$?
    classify_absent_grep_status "${status}" "${file}" "${claim}"
  fi
}

assert_text_absent() {
  local text=$1
  local pattern=$2
  local claim=$3
  local status

  if grep -Fq -- "${pattern}" <<<"${text}"; then
    classify_absent_grep_status 0 'extracted text' "${claim}"
  else
    status=$?
    classify_absent_grep_status "${status}" 'extracted text' "${claim}"
  fi
}

assert_text_present() {
  local text=$1
  local pattern=$2
  local claim=$3
  local status

  if grep -Fq -- "${pattern}" <<<"${text}"; then
    return
  else
    status=$?
  fi
  if [[ ${status} -eq 1 ]]; then
    fail "${claim}"
  fi
  fail "could not search extracted text for ${claim}; grep exited ${status}"
}

[[ -f "${PAGE}" && -s "${PAGE}" ]] || fail 'verify-images/index.html must be a non-empty regular file'

for panel in view-reference view-walkthrough; do
  panel_text=$(python3 "${EXTRACTOR}" text --within "${panel}" "${PAGE}") \
    || fail "could not extract text from ${panel}"
  assert_text_present "${panel_text}" "${REQUIRED_SENTENCE}" \
    "${panel} extracted text is missing the required verification sentence"
done

extracted_text=$(python3 "${EXTRACTOR}" text "${PAGE}") \
  || fail 'could not extract text from the whole page'

assert_text_absent "${extracted_text}" "${REJECTED_VISIBLE_PHRASE}" \
  "extracted text contains rejected wording: ${REJECTED_VISIBLE_PHRASE}"
assert_text_absent "${extracted_text}" "${REJECTED_SHORT_PHRASE}" \
  "extracted text contains rejected wording: ${REJECTED_SHORT_PHRASE}"

jsonld_scripts=$(python3 "${EXTRACTOR}" jsonld "${PAGE}") \
  || fail 'could not extract JSON-LD scripts'

set +e
faq_result=$(printf '%s' "${jsonld_scripts}" | python3 -c '
import json
import sys

sentence = sys.argv[1]

def reject_duplicate_member(pairs):
    value = {}
    for name, member in pairs:
        if name in value:
            raise ValueError(f"duplicate JSON member {name!r}")
        value[name] = member
    return value

try:
    scripts = json.load(sys.stdin)
except json.JSONDecodeError as error:
    print(f"JSON-LD script list parse error: {error}", file=sys.stderr)
    sys.exit(3)

faq_pages = []
for index, script in enumerate(scripts, start=1):
    try:
        value = json.loads(script, object_pairs_hook=reject_duplicate_member)
    except (json.JSONDecodeError, ValueError) as error:
        print(f"JSON-LD parse error in script {index}: {error}", file=sys.stderr)
        sys.exit(3)
    if not isinstance(value, dict):
        print(f"jsonld-root-shape:{index}")
        sys.exit(0)
    if "@graph" in value:
        print(f"jsonld-graph-shape:{index}")
        sys.exit(0)
    if not isinstance(value.get("@type"), str):
        print(f"jsonld-type-shape:{index}")
        sys.exit(0)
    if value["@type"] == "FAQPage":
        faq_pages.append(value)

if len(faq_pages) != 1:
    print(f"faq-page-count:{len(faq_pages)}")
    sys.exit(0)

faq_page = faq_pages[0]
if faq_page.get("@context") != "https://schema.org":
    print("faq-context")
    sys.exit(0)

entities = faq_page.get("mainEntity")
if not isinstance(entities, list):
    print("faq-main-entity")
    sys.exit(0)

question_name = "Why does the dashboard show Trivy scan results are advisory?"
questions = []
for entity in entities:
    if not isinstance(entity, dict):
        continue
    if "@type" in entity and not isinstance(entity["@type"], str):
        print("faq-question-type-shape")
        sys.exit(0)
    if "acceptedAnswer" in entity:
        entity_answer = entity["acceptedAnswer"]
        if not isinstance(entity_answer, dict):
            print("faq-accepted-answer-shape")
            sys.exit(0)
        if "@type" in entity_answer and not isinstance(entity_answer["@type"], str):
            print("faq-answer-type-shape")
            sys.exit(0)
        if "text" in entity_answer and not isinstance(entity_answer["text"], str):
            print("faq-answer-text-shape")
            sys.exit(0)
    if entity.get("@type") == "Question" and entity.get("name") == question_name:
        questions.append(entity)
if len(questions) != 1:
    print(f"faq-question-count:{len(questions)}")
    sys.exit(0)

answer = questions[0].get("acceptedAnswer")
if not isinstance(answer, dict):
    print("faq-accepted-answer-shape")
    sys.exit(0)
if not isinstance(answer.get("@type"), str):
    print("faq-answer-type-shape")
    sys.exit(0)
if answer["@type"] != "Answer":
    print("faq-answer-type")
    sys.exit(0)
if not isinstance(answer.get("text"), str):
    print("faq-answer-text-shape")
    sys.exit(0)
if sentence not in answer["text"]:
    print("faq-answer-text")
    sys.exit(0)

other_answer_count = sum(
    1
    for entity in entities
    if entity is not questions[0]
    and isinstance(entity, dict)
    and isinstance(entity.get("acceptedAnswer"), dict)
    and isinstance(entity["acceptedAnswer"].get("text"), str)
    and sentence in entity["acceptedAnswer"]["text"]
)
if other_answer_count:
    print(f"faq-other-answer-count:{other_answer_count}")
    sys.exit(0)

print("ok")
' "${REQUIRED_SENTENCE}")
jsonld_status=$?
set -e

if [[ ${jsonld_status} -eq 3 ]]; then
  fail 'JSON-LD parse error'
elif [[ ${jsonld_status} -ne 0 ]]; then
  fail 'could not inspect JSON-LD FAQ content'
fi

case ${faq_result} in
  ok) ;;
  faq-page-count:*) fail "expected exactly one supported top-level FAQPage root; found ${faq_result#*:}" ;;
  jsonld-root-shape:*) fail "JSON-LD script ${faq_result#*:} has a root shape this check does not inspect" ;;
  jsonld-graph-shape:*) fail "JSON-LD script ${faq_result#*:} has an @graph shape this check does not inspect" ;;
  jsonld-type-shape:*) fail "JSON-LD script ${faq_result#*:} has an @type shape this check does not inspect" ;;
  faq-context) fail 'the JSON-LD FAQPage object must have @context https://schema.org' ;;
  faq-main-entity) fail 'the JSON-LD FAQPage object must have a mainEntity list' ;;
  faq-question-type-shape) fail 'a mainEntity item has an @type shape this check does not inspect' ;;
  faq-question-count:*) fail "expected exactly one FAQ Question named 'Why does the dashboard show Trivy scan results are advisory?'; found ${faq_result#*:}" ;;
  faq-accepted-answer-shape) fail 'a FAQ acceptedAnswer has a shape this check does not inspect' ;;
  faq-answer-type-shape) fail 'a FAQ acceptedAnswer has an @type shape this check does not inspect' ;;
  faq-answer-type) fail 'the target FAQ Question acceptedAnswer must have @type Answer' ;;
  faq-answer-text-shape) fail 'a FAQ acceptedAnswer.text has a shape this check does not inspect' ;;
  faq-answer-text) fail 'the target FAQ Question acceptedAnswer.text is missing the required verification sentence' ;;
  faq-other-answer-count:*) fail "${faq_result#*:} other FAQ answer(s) contain the required verification sentence" ;;
  *) fail "could not inspect JSON-LD FAQ content: ${faq_result}" ;;
esac

trivy_count=$(python3 "${EXTRACTOR}" count --id trivy "${PAGE}") \
  || fail 'could not count elements with id="trivy"'
[[ ${trivy_count} -eq 1 ]] \
  || fail "verify-images/index.html must contain exactly one element with id=\"trivy\"; found ${trivy_count}"

# The blog tree is excluded because blog/the-healthcheck-that-wasnt-stripped/index.html
# legitimately quotes Liquid or Go template syntax as post content.
for rendered_page in "${SITE_DIR}/index.html" "${PAGE}"; do
  [[ -f ${rendered_page} ]] || fail "required rendered page is missing: ${rendered_page}"
  assert_token_absent "${rendered_page}" '\{\{|\{%' 'rendered page contains raw Liquid syntax'
done

# #1566 removed the dashboard registry controls. The extractor constructs the
# rendered HTML5 tree, so this measures the server-rendered control directly.
DASHBOARD_PAGE="${SITE_DIR}/index.html"
[[ -f "${DASHBOARD_PAGE}" ]] || fail 'required rendered dashboard page is missing: index.html'

registry_button_count=$(python3 "${EXTRACTOR}" count --class registry-btn "${DASHBOARD_PAGE}") \
  || fail "could not count elements whose class list contains \"registry-btn\" in ${DASHBOARD_PAGE}"
[[ ${registry_button_count} -eq 0 ]] \
  || fail "${DASHBOARD_PAGE} must not contain elements whose class list contains \"registry-btn\"; found ${registry_button_count}"

# The link to the image list and the list go together: a site published without
# the list must not link to it.
if [[ -f "${SITE_DIR}/images.json" ]]; then
  image_list_href=$(python3 "${EXTRACTOR}" attribute href --id image-list-link "${DASHBOARD_PAGE}") \
    || fail 'the dashboard does not link to the images.json it is published with'
  [[ ${image_list_href} == /docker-containers/images.json ]] \
    || fail "the dashboard links to ${image_list_href} instead of its images.json"
else
  image_list_links=$(python3 "${EXTRACTOR}" count --id image-list-link "${DASHBOARD_PAGE}") \
    || fail "could not count the image list links in ${DASHBOARD_PAGE}"
  [[ ${image_list_links} -eq 0 ]] || fail 'dashboard links to a missing images.json'
fi

dashboard_text=$(python3 "${EXTRACTOR}" text "${DASHBOARD_PAGE}") \
  || fail 'could not extract rendered dashboard text'
assert_text_present "${dashboard_text}" \
  'published to GHCR' \
  'rendered dashboard hero does not name GHCR as the publication registry'
assert_text_present "${dashboard_text}" \
  'Docker Hub mirrored on a best-effort basis.' \
  'rendered dashboard hero is missing the qualified Docker Hub mirror claim'
assert_text_absent "${dashboard_text}" \
  'published to GHCR and Docker Hub' \
  'rendered dashboard hero still makes an unqualified Docker Hub publication claim'

DASHBOARD_JS="${SITE_DIR}/assets/js/dashboard.js"
[[ -f ${DASHBOARD_JS} ]] || fail 'rendered dashboard.js is missing'
node - "${DASHBOARD_JS}" <<'NODE' || fail 'persisted Docker Hub preference did not resolve to a GHCR pull command'
const fs = require('fs');
const dashboardPath = process.argv[2];
const pullInput = {
  value: '',
  addEventListener: function () {},
  select: function () {}
};
const pullSection = {
  dataset: { ghcrBase: 'ghcr.io/oorabona/confirmed-image', defaultTag: 'confirmed-tag' },
  querySelector: function (selector) { return selector === '.pull-input' ? pullInput : {}; }
};
const card = {
  dataset: { container: 'confirmed-image' },
  querySelector: function (selector) {
    return selector === '.pull-section' ? pullSection : null;
  },
  querySelectorAll: function () { return []; },
  classList: { contains: function () { return false; } }
};

global.localStorage = {
  getItem: function (key) { return key === 'preferredRegistry' ? 'dockerhub' : null; },
  setItem: function () {}
};
global.document = {
  addEventListener: function (event, listener) {
    if (event === 'DOMContentLoaded') listener();
  },
  getElementById: function (id) {
    return id === 'pull-confirmed-image' ? pullInput : null;
  },
  querySelector: function () { return null; },
  querySelectorAll: function (selector) {
    if (selector === '.registry-btn[data-registry]' || selector === '.registry-btn') return [];
    if (selector === '.container-card') return [card];
    if (selector === 'input[id^="pull-"]') return [pullInput];
    return [];
  }
};

eval(fs.readFileSync(dashboardPath, 'utf8'));
const expected = 'docker pull ghcr.io/oorabona/confirmed-image:confirmed-tag';
if (pullInput.value !== expected || pullInput.value.includes('undefined')) {
  throw new Error('expected ' + expected + ', got ' + pullInput.value);
}
console.log('PASS: persisted dockerhub preference resolved to GHCR');
NODE

node - "${DASHBOARD_JS}" <<'NODE' || fail 'dashboard did not degrade to the GHCR default when storage throws'
const fs = require('fs');
const dashboardPath = process.argv[2];
const pullInput = {
  value: '',
  addEventListener: function () {},
  select: function () {}
};
const pullSection = {
  dataset: { ghcrBase: 'ghcr.io/oorabona/confirmed-image', defaultTag: 'confirmed-tag' },
  querySelector: function (selector) { return selector === '.pull-input' ? pullInput : {}; }
};
const card = {
  dataset: { container: 'confirmed-image' },
  querySelector: function (selector) {
    return selector === '.pull-section' ? pullSection : null;
  },
  querySelectorAll: function () { return []; },
  classList: { contains: function () { return false; } }
};
const registryButton = {
  dataset: { registry: 'ghcr' },
  addEventListener: function (event, listener) {
    if (event === 'click') this.clickListener = listener;
  },
  classList: { toggle: function () {} },
  setAttribute: function () {}
};

global.localStorage = {
  getItem: function () { throw new Error('storage reads are denied'); },
  setItem: function () { throw new Error('storage writes are denied'); }
};
global.document = {
  addEventListener: function (event, listener) {
    if (event === 'DOMContentLoaded') listener();
  },
  getElementById: function (id) {
    return id === 'pull-confirmed-image' ? pullInput : null;
  },
  querySelector: function () { return null; },
  querySelectorAll: function (selector) {
    if (selector === '.registry-btn[data-registry]' || selector === '.registry-btn') return [registryButton];
    if (selector === '.container-card') return [card];
    if (selector === 'input[id^="pull-"]') return [pullInput];
    return [];
  }
};

eval(fs.readFileSync(dashboardPath, 'utf8'));
registryButton.clickListener.call(registryButton);
const expected = 'docker pull ghcr.io/oorabona/confirmed-image:confirmed-tag';
if (pullInput.value !== expected || pullInput.value.includes('undefined')) {
  throw new Error('expected ' + expected + ', got ' + pullInput.value);
}
console.log('PASS: dashboard storage errors preserve the GHCR default');
NODE

THEME_JS="${SITE_DIR}/assets/js/theme.js"
[[ -f ${THEME_JS} ]] || fail 'rendered theme.js is missing'
node - "${THEME_JS}" <<'NODE' || fail 'theme manager did not continue when storage throws'
const fs = require('fs');
const themePath = process.argv[2];
const attributes = {};

global.localStorage = {
  getItem: function () { throw new Error('storage reads are denied'); },
  setItem: function () { throw new Error('storage writes are denied'); }
};
global.window = {
  matchMedia: function () { return { matches: true }; }
};
global.document = {
  documentElement: {
    setAttribute: function (name, value) { attributes[name] = value; }
  },
  body: { classList: { contains: function () { return false; } } },
  querySelector: function () { return null; },
  addEventListener: function (event, listener) {
    if (event === 'DOMContentLoaded') listener();
  }
};

eval(fs.readFileSync(themePath, 'utf8'));
window.ThemeManager.toggleTheme();
if (attributes['data-theme'] !== 'light' || window.ThemeManager.currentTheme !== 'light') {
  throw new Error('expected light theme after toggle, got ' + attributes['data-theme']);
}
console.log('PASS: theme manager continues when storage errors');
NODE

echo 'PASS: dashboard registry controls are absent'

# The command that checks a signature is given by digest, on the page of an image
# and as the one example of the guide. Every other text sends to them.
python3 - "${SITE_DIR}" "${WITH_CONTAINERS}" <<'PY' || fail 'a page gives a wrong verification command'
import json
import pathlib
import re
import sys

import html5lib

site = pathlib.Path(sys.argv[1])
by_digest = re.compile(
    r"gh attestation verify oci://ghcr\.io/[a-z0-9./_-]+(<container>)?@sha256:([a-f0-9]{64}|<digest>)"
    r" --repo [a-z0-9-]+/docker-containers --predicate-type https://spdx\.dev/Document/v2\.3"
)
VERIFY = "gh attestation verify oci:"

# An image can have no document, or one that is not usable, and the next build can
# fail to sign too. These sentences are read on a pull request only: the real site
# also holds the README files, and a sentence there must not stop its deployment.
deploying = sys.argv[2] == "true"
assured = re.compile(
    r"\b(?:no|without) (?:login|auth\w*)\b"
    r"|\b(?:every|each) (?:build|image|artifact|one) (?:ships|produces|is signed|signed)[^.]*"
    r"|\bthere is none for it\b|\bbuild of the image makes\b|\bone is made when\b"
    r"|\bsigned with Sigstore, and shipped\b|\band a signed SBOM\b|\bSBOM per build\b",
    re.I,
)


def refuse(path, claim):
    sys.exit(f"{path.relative_to(site)}: {claim}")


def ids(element):
    return {e.get("id") for e in element.iter()} - {None}


def links(element):
    return [e.get("href", "") for e in element.iter("a")]


def strings(value):
    """The strings of an attribute: itself, or those of the JSON that it holds."""
    if isinstance(value, str):
        return [value]
    return [s for v in (value.values() if isinstance(value, dict) else value if isinstance(value, list) else []) for s in strings(v)]


def given(element):
    """Each text that gives the command: the smallest element around it, and what a
    button copies or a script shows, which are attributes."""
    found = []
    for e in element.iter():
        text = "".join(e.itertext())
        if VERIFY in text and not any(VERIFY in "".join(child.itertext()) for child in e):
            found.append(" ".join(text.split()).removeprefix("$ "))
        for value in e.attrib.values():
            if VERIFY in value:
                found += [s for s in strings(json.loads(value) if value[0] in "[{" else value) if VERIFY in s]
    return found


guide = html5lib.parse((site / "verify-images/index.html").read_text(encoding="utf-8"), namespaceHTMLElements=False)
# The two articles that used to give a command
articles = ("zero-touch-docker-sbom-sigstore-upstream-tracking", "docker-catalog-supply-chain-anatomy")

for path in sorted(site.rglob("*.html")):
    page = html5lib.parse(path.read_text(encoding="utf-8"), namespaceHTMLElements=False)
    words = " ".join("".join(page.itertext()).split())
    commands = given(page)
    if any("cosign verify" in text for text in (words, *(value for e in page.iter() for value in e.attrib.values()))):
        refuse(path, "gives `cosign verify`")
    for command in commands:
        if not by_digest.fullmatch(command):
            refuse(path, f"gives a verification command that is not by digest with its document type: {command[:300]}")
    if path.parent.name in articles:
        if not any("/verify-images/" in href for article in page.iter("article") for href in links(article)):
            refuse(path, "the article does not send to the guide")
    for href in links(page):
        address, _, fragment = href.partition("#")
        if fragment and address.endswith("/verify-images/") and fragment not in ids(guide):
            refuse(path, f"sends to a part of the guide that does not exist: {href}")
    # Tooltips and descriptions are read too.
    spoken = " ".join([words, *(e.get(name, "") for e in page.iter() for name in ("title", "content"))])
    assurance = None if deploying else assured.search(spoken)
    if assurance:
        refuse(path, f"gives an assurance that is not true of every image: {assurance[0]}")
    place = path.relative_to(site).parts[0]
    if commands and place not in ("container", "verify-images"):
        refuse(path, "gives a verification command instead of a link to the guide")
    if place == "verify-images":
        example = next((e for e in page.iter() if e.get("id") == "verify-example"), None)
        if example is None or commands != given(example) or words.count(VERIFY) != 1:
            refuse(path, f"gives {len(commands)} verification commands instead of one example")
        shown, copied = " ".join("".join(example.find("pre").itertext()).split()), example.get("data-copy")
        if copied is None:
            # Without any signed image, the form of the command, which cannot be run
            if "<digest>" not in shown or example.find(".//button") is not None:
                refuse(path, "offers to copy an example that is not a command")
        elif shown != "$ " + copied or "<digest>" in copied:
            refuse(path, "the example copied is not the example shown")
        # The reference is hidden while the walkthrough is shown: only the address
        # of the page opens it.
        walkthrough = next(e for e in page.iter() if "verify-walkthrough" in e.get("class", "").split())
        if not any(href.endswith("/verify-images/#verifying-the-sbom-attestation") for href in links(walkthrough)):
            refuse(path, "the walkthrough does not open the reference on its example")
        if any(href.startswith("#") and href[1:] not in ids(walkthrough) for href in links(walkthrough)):
            refuse(path, "the walkthrough sends to a part of the page that is hidden")
        # What a reader sees: the structured data of the page does not count.
        prose = [" ".join("".join(e.itertext()).split()) for e in page.iter() if e.tag in ("li", "p")]
        for limit in ("needs a gh that is signed in", "packages are those of the amd64 image", "An image can have no signature"):
            if not any(limit in sentence for sentence in prose):
                refuse(path, f"does not say: {limit}")
    for element in page.iter():
        if element.get("id") == "readme" and (given(element) or "gh attestation verify" in "".join(element.itertext())):
            refuse(path, "the README gives a verification command")
PY

if [[ ${WITH_CONTAINERS} == true ]]; then
  # docs/site/_data/containers.yml is generated and gitignored, so the required
  # check's dataless build renders no cards. Keep this positive control with the
  # data-backed assertions rather than letting it fail on every pull request.
  # The control is sslh because postgres' publication is not confirmed until #1575.
  [[ -d "${SITE_DIR}/container" ]] || fail 'no container pages found'
  container_pages_file=$(mktemp) || fail 'could not create a temporary container-page list'
  if ! find "${SITE_DIR}/container" -mindepth 2 -maxdepth 2 -name index.html -print0 > "${container_pages_file}"; then
    rm -f "${container_pages_file}"
    fail 'could not collect container pages'
  fi
  mapfile -d '' -t container_pages < "${container_pages_file}"
  rm -f "${container_pages_file}"
  [[ ${#container_pages[@]} -gt 0 ]] || fail 'no container pages found'

  sslh_pull_command=$(python3 "${EXTRACTOR}" attribute value --id pull-sslh "${DASHBOARD_PAGE}") \
    || fail "could not read the value of #pull-sslh in ${DASHBOARD_PAGE}"
  expected_sslh_pull_command_pattern='^docker pull ghcr\.io/oorabona/sslh:[^[:space:]]+$'
  [[ ${sslh_pull_command} =~ ${expected_sslh_pull_command_pattern} ]] \
    || fail "${DASHBOARD_PAGE} #pull-sslh must name ghcr.io/oorabona/sslh with a non-empty tag; found \"${sslh_pull_command}\""

  postgres_page="${SITE_DIR}/container/postgres/index.html"
  sslh_page="${SITE_DIR}/container/sslh/index.html"
  [[ -f ${postgres_page} ]] || fail 'container/postgres/index.html must exist with --with-containers'
  [[ -f ${sslh_page} ]] || fail 'container/sslh/index.html must exist with --with-containers'
  postgres_variants_count=$(python3 "${EXTRACTOR}" count --class variants-table "${postgres_page}") \
    || fail 'could not count elements whose class list contains "variants-table" in container/postgres/index.html'
  [[ ${postgres_variants_count} -ge 1 ]] \
    || fail 'container/postgres/index.html is missing an element whose class list contains "variants-table"'
  sslh_variants_count=$(python3 "${EXTRACTOR}" count --class variants-table "${sslh_page}") \
    || fail 'could not count elements whose class list contains "variants-table" in container/sslh/index.html'
  [[ ${sslh_variants_count} -eq 0 ]] \
    || fail "container/sslh/index.html must not contain an element whose class list contains \"variants-table\"; found ${sslh_variants_count}"
  for container_page in "${postgres_page}" "${sslh_page}"; do
    assert_token_absent "${container_page}" '\{\{|\{%' 'container page contains raw Liquid syntax'
  done

  for container_page in "${container_pages[@]}"; do
    assert_token_absent "${container_page}" 'n/a — runtime' \
      'container disclosure metric contains a runtime placeholder'
    assert_token_absent "${container_page}" '<span class="disclosure__metric">[[:space:]]*sha256:[[:space:]]*</span>' \
      'container disclosure metric contains a bare sha256 prefix'
  done
fi
