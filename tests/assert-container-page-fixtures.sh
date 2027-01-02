#!/usr/bin/env bash

set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "usage: $0 <rendered-fixture-site-directory>" >&2
  exit 2
fi

SITE_DIR=$1
EXTRACTOR="$(dirname "$0")/rendered-html.py"

fail() {
  echo "FAIL: ${PAGE}: $1" >&2
  exit 1
}

classify_grep_status() {
  local status=$1
  local claim=$2
  local expected=${3:-present}

  case ${expected} in
    present|absent) ;;
    *) fail "unknown grep expectation ${expected}" ;;
  esac

  case ${status} in
    0)
      [[ ${expected} == present ]] || fail "${claim}"
      ;;
    1)
      [[ ${expected} == absent ]] || fail "${claim}"
      ;;
    *) fail "could not evaluate ${claim}; grep exited ${status}" ;;
  esac
}

count_literal() {
  local needle=$1
  local file=$2
  local matches
  local grep_status

  set +e
  matches=$(grep -oF -- "${needle}" "${file}")
  grep_status=$?
  set -e
  case ${grep_status} in
    0) printf '%s\n' "$(printf '%s\n' "${matches}" | wc -l)" ;;
    1) printf '0\n' ;;
    *) fail "could not count ${needle}; grep exited ${grep_status}" ;;
  esac
}

assert_page() {
  local container=$1
  local expected_tag=$2
  local evidence_state=$3
  local expected_as_of=$4
  local expected_critical=$5
  local expected_high=$6
  local expected_medium=$7
  local expected_low=$8
  local expected_info=$9
  local expected_attestation=${10}
  local sibling_tag=${11}
  PAGE="${SITE_DIR}/container/${container}/index.html"
  [[ -f "${PAGE}" && -s "${PAGE}" ]] || fail 'container fixture page must be a non-empty regular file'

  local aria_selected
  aria_selected=$(python3 "${EXTRACTOR}" attribute aria-selected --class selected "${PAGE}") \
    || fail 'could not read aria-selected from the element with class token selected'
  [[ ${aria_selected} == true ]] || fail "selected element must have aria-selected=true; found ${aria_selected}"

  local aria_selected_count
  aria_selected_count=$(count_literal 'aria-selected="true"' "${PAGE}")
  [[ ${aria_selected_count} -eq 1 ]] || fail "expected exactly one aria-selected=\"true\"; found ${aria_selected_count}"

  local selected_tag
  selected_tag=$(python3 "${EXTRACTOR}" attribute data-tag --class selected "${PAGE}") \
    || fail 'could not read data-tag from the element with class token selected'
  [[ ${selected_tag} == "${expected_tag}" ]] || fail "selected element does not name ${expected_tag}; found ${selected_tag}"

  local security_text
  security_text=$(python3 "${EXTRACTOR}" text --within security-scan "${PAGE}") \
    || fail 'could not extract security-scan text'
  local trust_text
  trust_text=$(python3 "${EXTRACTOR}" text --within trust-posture "${PAGE}") \
    || fail 'could not extract trust-posture text'
  case ${expected_attestation} in
    'SBOM ATTESTED'|'NO SIGNED SBOM') ;;
    *) fail "unknown selected-variant attestation state ${expected_attestation}" ;;
  esac
  if grep -Fq -- "${expected_attestation}" <<<"${trust_text}"; then
    :
  else
    classify_grep_status $? "trust strip does not show ${expected_attestation}"
  fi
  if grep -Fq -- "${expected_tag}" <<<"${security_text}"; then
    :
  else
    classify_grep_status $? "security-scan heading does not name selected tag ${expected_tag}"
  fi

  case ${evidence_state} in
    evidenced)
      for sentinel in \
        "${expected_as_of}" \
        "${expected_critical}Critical" \
        "${expected_high}High" \
        "${expected_medium}Medium" \
        "${expected_low}Low" \
        "${expected_info}Info"; do
        if grep -Fq -- "${sentinel}" <<<"${security_text}"; then
          :
        else
          classify_grep_status $? "security-scan is missing selected variant sentinel ${sentinel}"
        fi
      done
      ;;
    absent)
      if grep -Fq -- "No security evidence is recorded for image ${expected_tag}." <<<"${security_text}"; then
        :
      else
        classify_grep_status $? "security-scan is missing the no-security-evidence wording for ${expected_tag}"
      fi
      ;;
    not-recorded)
      if grep -Fq -- "No security evidence is recorded for image ${expected_tag}." <<<"${security_text}"; then
        :
      else
        classify_grep_status $? "security-scan is missing the no-security-evidence wording for ${expected_tag}"
      fi
      if grep -Fq -- 'data-scan-count=' "${PAGE}"; then
        classify_grep_status 0 'security-scan renders a severity count for an unrecognized evidence source' absent
      else
        classify_grep_status $? 'could not check security-scan for a severity count' absent
      fi
      ;;
    *)
      fail "unknown selected-variant evidence state ${evidence_state}"
      ;;
  esac

  if [[ -n ${sibling_tag} ]]; then
    if grep -Fq -- "${sibling_tag}" <<<"${security_text}"; then
      classify_grep_status 0 "security-scan names sibling tag ${sibling_tag}" absent
    else
      classify_grep_status $? "could not check security-scan for sibling tag ${sibling_tag}" absent
    fi
  fi
}

assert_selected_image_consumers() {
  local container=$1
  local expected_tag=$2
  local stale_tag=$3
  local expected_version=$4
  local expected_flavor=$5
  PAGE="${SITE_DIR}/container/${container}/index.html"
  [[ -f "${PAGE}" && -s "${PAGE}" ]] || fail 'container fixture page must be a non-empty regular file'

  local action_bar_tag
  action_bar_tag=$(python3 "${EXTRACTOR}" attribute data-default-tag --id variant-action-bar "${PAGE}") \
    || fail 'could not read data-default-tag from variant-action-bar'
  [[ ${action_bar_tag} == "${expected_tag}" ]] \
    || fail "variant-action-bar default tag does not name ${expected_tag}; found ${action_bar_tag}"

  local action_bar_version
  action_bar_version=$(python3 "${EXTRACTOR}" attribute data-default-version --id variant-action-bar "${PAGE}") \
    || fail 'could not read data-default-version from variant-action-bar'
  [[ ${action_bar_version} == "${expected_version}" ]] \
    || fail "variant-action-bar default version does not name ${expected_version}; found ${action_bar_version}"

  local action_bar_flavor
  action_bar_flavor=$(python3 "${EXTRACTOR}" attribute data-default-flavor --id variant-action-bar "${PAGE}") \
    || fail 'could not read data-default-flavor from variant-action-bar'
  [[ ${action_bar_flavor} == "${expected_flavor}" ]] \
    || fail "variant-action-bar default flavor does not name ${expected_flavor}; found ${action_bar_flavor}"

  local noscript_markup
  noscript_markup=$(awk '/<noscript>/{inside=1} inside{print} /<\/noscript>/{exit}' "${PAGE}")
  [[ -n ${noscript_markup} ]] || fail 'could not extract variant-action-bar noscript markup'

  local selected_pull="docker pull ghcr.io/fixture-owner/${container}:${expected_tag}"
  if grep -Fq -- "${selected_pull}" <<<"${noscript_markup}"; then
    :
  else
    classify_grep_status $? "noscript pull command does not name selected tag ${expected_tag}"
  fi

  if grep -Fq -- 'gh attestation verify' <<<"${noscript_markup}"; then
    classify_grep_status 0 'noscript gives a verification command for an image without signed document' absent
  else
    classify_grep_status $? 'could not check the noscript verification command' absent
  fi

  if grep -Fq -- "${stale_tag}" <<<"${noscript_markup}"; then
    classify_grep_status 0 "noscript commands name stale tag ${stale_tag}" absent
  else
    classify_grep_status $? "could not check noscript commands for stale tag ${stale_tag}" absent
  fi

  local provenance_sections
  local grep_status
  set +e
  provenance_sections=$(grep -oE -- '<section class="provenance"[^>]*>' "${PAGE}")
  grep_status=$?
  set -e
  classify_grep_status "${grep_status}" 'could not find provenance sections'

  local visible_provenance_count=0
  local provenance_section
  while IFS= read -r provenance_section; do
    if [[ ${provenance_section} != *'style="display:none"'* ]]; then
      visible_provenance_count=$((visible_provenance_count + 1))
      case ${provenance_section} in
        *"data-variant-tag=\"${expected_tag}\""*) ;;
        *) fail "visible provenance section does not name ${expected_tag}" ;;
      esac
    fi
  done <<<"${provenance_sections}"
  [[ ${visible_provenance_count} -eq 1 ]] \
    || fail "expected exactly one visible provenance section; found ${visible_provenance_count}"
}

assert_variant_action_bar_options() {
  local container=$1
  local empty_version=$2
  local populated_version=$3
  local expected_flavors=$4
  PAGE="${SITE_DIR}/container/${container}/index.html"
  [[ -f "${PAGE}" && -s "${PAGE}" ]] || fail 'container fixture page must be a non-empty regular file'

  local versions
  versions=$(python3 "${EXTRACTOR}" attribute data-versions --id variant-action-bar "${PAGE}") \
    || fail 'could not read data-versions from variant-action-bar'
  [[ ${versions} == *"\"tag\":\"${empty_version}\""* ]] \
    || fail "version list omits empty version ${empty_version}"
  [[ ${versions} == *"\"tag\":\"${populated_version}\""* ]] \
    || fail "version list omits populated version ${populated_version}"

  local flavors
  flavors=$(python3 "${EXTRACTOR}" attribute data-flavors --id variant-action-bar "${PAGE}") \
    || fail 'could not read data-flavors from variant-action-bar'
  local flavor
  IFS=',' read -r -a expected_flavor_list <<< "${expected_flavors}"
  for flavor in "${expected_flavor_list[@]}"; do
    [[ ${flavors} == *"\"name\":\"${flavor}\""* ]] \
      || fail "flavor list omits ${flavor} from a later version"
  done
}

assert_summary_metric() {
  local container=$1
  local title=$2
  local expected_metric=$3
  PAGE="${SITE_DIR}/container/${container}/index.html"
  [[ -f "${PAGE}" && -s "${PAGE}" ]] || fail 'container fixture page must be a non-empty regular file'

  local summary_markup
  summary_markup=$(awk -v title="${title}" '
    index($0, "<span class=\"disclosure__title\">" title "</span>") { in_summary = 1 }
    in_summary { print }
    in_summary && /<\/summary>/ { exit }
  ' "${PAGE}")
  [[ -n ${summary_markup} ]] || fail "could not extract ${title} summary"

  local metric_hook=''
  case ${title} in
    'Package summary') metric_hook='sbom-summary-metric' ;;
    'Recent changes') metric_hook='changelog-summary-metric' ;;
    'Build history') metric_hook='history-summary-metric' ;;
  esac

  local metric_element="<span class=\"disclosure__metric\">${expected_metric}</span>"
  if [[ -n ${metric_hook} ]]; then
    metric_element="<span class=\"disclosure__metric\" id=\"${metric_hook}\">${expected_metric}</span>"
  fi
  if grep -Fq -- "${metric_element}" <<<"${summary_markup}"; then
    :
  else
    classify_grep_status $? "${title} summary is missing metric ${metric_element}"
  fi
}

for container in fixture-detail-summary-metrics fixture-detail-summary-no-changes; do
  PAGE="${SITE_DIR}/container/${container}/index.html"
  stats_text=$(python3 "${EXTRACTOR}" text --within container-stats "${PAGE}") \
    || fail 'could not extract the statistics text'
  [[ ${stats_text} == *'DOCKER HUB PULLS 328.7K '* ]] || fail 'Docker Hub pulls are not shown'
  if [[ ${container} == fixture-detail-summary-metrics ]]; then
    [[ "${stats_text} " == *'GHCR DOWNLOADS 434.3K '* ]] || fail 'GHCR downloads are not shown'
  else
    [[ ${stats_text} != *'GHCR DOWNLOADS'* ]] || fail 'GHCR downloads are shown without a recorded total'
  fi
done

assert_page fixture-first-empty-later-evidence retained-evidence-alpine evidenced 2026-09-12 0 1 0 0 0 'NO SIGNED SBOM' retained-evidence-sibling
assert_selected_image_consumers fixture-first-empty-later-evidence retained-evidence-alpine current-without-variant retained-evidence alpine
assert_variant_action_bar_options fixture-first-empty-later-evidence current-without-variant retained-evidence alpine,sibling
assert_page fixture-no-security-evidence no-evidence-alpine absent '' '' '' '' '' '' 'NO SIGNED SBOM' ''
assert_page fixture-selected-security-evidence selected-evidence-alpine evidenced 2026-09-12 0 0 0 0 0 'NO SIGNED SBOM' selected-evidence-sibling
assert_page fixture-contract-invalid-security-evidence bogus-source-alpine not-recorded '' '' '' '' '' '' 'SBOM ATTESTED' ''
assert_summary_metric fixture-detail-summary-metrics 'Package summary' '55 packages · linux/amd64'
assert_summary_metric fixture-detail-summary-metrics 'Recent changes' '+2 −1 ~3'
assert_summary_metric fixture-detail-summary-metrics 'Build history' '2 images'
assert_summary_metric fixture-detail-summary-metrics 'Built-in extensions' 'repository configuration'
assert_summary_metric fixture-detail-summary-no-changes 'Package summary' '0 packages · linux/amd64'
assert_summary_metric fixture-detail-summary-no-changes 'Recent changes' '+0 −0 ~0'
assert_summary_metric fixture-detail-summary-no-changes 'Build history' '1 image'
assert_summary_metric fixture-no-security-evidence 'Package summary' 'unknown'
assert_summary_metric fixture-no-security-evidence 'Recent changes' 'unknown'
assert_summary_metric fixture-no-security-evidence 'Build history' 'unknown'

page_text() {
  python3 "${EXTRACTOR}" text "$@" "${PAGE}" || fail "could not extract the text of $*"
}
assert_says() {
  [[ $1 == *"$2"* ]] || fail "the page does not say: $2"
}
assert_silent() {
  [[ $1 != *"$2"* ]] || fail "the page says: $2"
}

# One page with a signed image, an unsigned one, an arm64-only tag and an unpublished tag.
PAGE="${SITE_DIR}/container/fixture-detail-summary-metrics/index.html"
SIGNED_COMMAND='gh attestation verify oci://ghcr.io/fixture-owner/fixture-detail-summary-metrics@sha256:2222222222222222222222222222222222222222222222222222222222222222 --repo fixture-owner/docker-containers --predicate-type https://spdx.dev/Document/v2.3'
python3 - "${PAGE}" "${SIGNED_COMMAND}" "${SITE_DIR}/container/fixture-detail-no-variants/index.html" <<'PY' || fail 'an image is not shown with its own published details'
import json
import sys
import html5lib

page = html5lib.parse(open(sys.argv[1], encoding="utf-8").read(), namespaceHTMLElements=False)
command = sys.argv[2]
windows = html5lib.parse(open(sys.argv[3], encoding="utf-8").read(), namespaceHTMLElements=False)


def check(claim, actual, expected):
    if actual != expected:
        sys.exit(f"{claim}: {actual!r} instead of {expected!r}")


def text(element):
    return " ".join("".join(element.itertext()).split())


def classes(element):
    return element.get("class", "").split()


elements = list(page.iter())
shown = {}
for section in elements:
    if section.tag == "section" and "provenance" in classes(section):
        rows = {}
        for row in section.iter():
            if "evidence-row" in classes(row):
                rows[text(row.find("dt"))] = row.find("dd")
        shown[section.get("data-variant-tag")] = (rows, text(section))

check("tags with details", sorted(shown),
      ["summary-metrics-alpine", "summary-metrics-arm", "summary-metrics-unsigned"])

rows, words = shown["summary-metrics-alpine"]
check("commit", (text(rows["Build commit"]), rows["Build commit"].find(".//code").get("title")), ("c" * 7, "c" * 40))
check("command shown", text(rows["Verify"].find(".//code")), command)
check("command copied", rows["Verify"].find(".//button").get("data-copy"), command)
check("source", "GHCR" in words and "linux/amd64" in words, True)
check("image used", text(rows["Images used"]), "docker.io/library/alpine:3.22@sha256:" + "4" * 64)

rows, words = shown["summary-metrics-unsigned"]
check("rows of an image without signature or build record",
      [name for name in ("Verify", "Build commit", "Images used") if name in rows], [])
check("base digest", "sha256:7777777" in text(rows["Base image digest"]), True)

rows, words = shown["summary-metrics-arm"]
check("rows of an arm64-only tag",
      [name for name in ("Verify", "Build commit", "Images used", "Base image digest", "Image created") if name in rows], [])
check("arm64 digest", "sha256:8888888" in words, True)
check("digest rows of each image", {tag: [name for name in rows if "digest" in name] for tag, (rows, _) in shown.items()},
      {"summary-metrics-alpine": ["Index digest", "Manifest digest (amd64)", "Manifest digest (arm64)"],
       "summary-metrics-unsigned": ["Manifest digest (amd64)", "Base image digest"],
       "summary-metrics-arm": ["Manifest digest (arm64)"]})

tabs = {e.get("data-tag"): e for e in elements if "variant-tag" in classes(e)}
check("odd package name", json.loads(tabs["summary-metrics-alpine"].get("data-sbom-packages")),
      {"generic": [{"n": "it's <b>odd</b>", "v": "1.0"}]})
check("odd package name in the changes",
      json.loads(tabs["summary-metrics-alpine"].get("data-changelog"))["changes"][0]["name"], "it's <b>odd</b>")
check("packages of an unsigned image", tabs["summary-metrics-unsigned"].get("data-sbom-summary"), None)
check("unpublished tag", sorted(k for k in tabs["summary-metrics-absent"].keys()
      if k in ("data-build-history", "data-image-digest", "data-build-args", "data-changelog")), [])

bar = next(e for e in elements if e.get("id") == "variant-action-bar")
variants = {v["tag"]: v for v in json.loads(bar.get("data-variants"))}
check("commands of the action bar", {tag: v["verify_command"] for tag, v in variants.items()},
      {"summary-metrics-alpine": command, "summary-metrics-unsigned": "",
       "summary-metrics-arm": "", "summary-metrics-absent": ""})
check("published", {tag: v["published"] for tag, v in variants.items()},
      {"summary-metrics-alpine": True, "summary-metrics-unsigned": True,
       "summary-metrics-arm": True, "summary-metrics-absent": False})
check("sizes of the action bar", {tag: [v["size_amd64"], v["size_arm64"]] for tag, v in variants.items()},
      {"summary-metrics-alpine": ["10.0MB", "9.0MB"], "summary-metrics-unsigned": ["11.0MB", ""],
       "summary-metrics-arm": ["", "8.0MB"], "summary-metrics-absent": ["", ""]})


def without_javascript(page):
    return [text(pre) for e in page.iter() if "vab-noscript" in classes(e) for pre in e.findall("pre")]


check("command without JavaScript", without_javascript(page),
      ["docker pull ghcr.io/fixture-owner/fixture-detail-summary-metrics:summary-metrics-alpine", command])

# The same four places for a Windows image, on a page without variants
command = ("gh attestation verify oci://ghcr.io/fixture-owner/fixture-detail-no-variants@sha256:" + "9" * 64
           + " --repo fixture-owner/docker-containers --predicate-type https://spdx.dev/Document/v2.3")
section = next(e for e in windows.iter("section") if "provenance" in classes(e))
verify = next(row for row in section.iter() if "evidence-row" in classes(row) and text(row.find("dt")) == "Verify")
check("Windows digest rows", [text(row.find("dt")) for row in section.iter()
      if "evidence-row" in classes(row) and "digest" in text(row.find("dt"))], ["Manifest digest (amd64)"])
check("Windows command shown", text(verify.find(".//code")), command)
check("Windows command copied", verify.find(".//button").get("data-copy"), command)
bar = next(e for e in windows.iter() if e.get("id") == "variant-action-bar")
check("Windows command of the action bar", [v["verify_command"] for v in json.loads(bar.get("data-variants"))], [command])
check("Windows commands without JavaScript", without_javascript(windows),
      ["docker pull ghcr.io/fixture-owner/fixture-detail-no-variants:1.0.0", command])
PY
assert_says "$(page_text --within builtin-extensions)" 'Declared in the configuration of the repository'
assert_silent "$(page_text --within build-arguments)" 'pg_builtin'
assert_says "$(page_text --within dependency-health)" 'from the repository configuration'

PAGE="${SITE_DIR}/container/fixture-detail-no-variants/index.html"
assert_summary_metric fixture-detail-no-variants 'Package summary' '3 packages · windows/amd64'
assert_says "$(page_text)" 'build details and packages are those of the windows/amd64 image'
assert_says "$(page_text)" 'Signed package list of the windows/amd64 image'
[[ $(python3 "${EXTRACTOR}" attribute title --class trust-badge--multi-arch "${PAGE}") == "View this image's platforms on GHCR" ]] \
  || fail 'an image of one platform is not named so'
[[ $(python3 "${EXTRACTOR}" attribute title --class trust-badge--multi-arch "${SITE_DIR}/container/fixture-detail-summary-metrics/index.html") == "View this image's multi-arch manifest on GHCR" ]] \
  || fail 'an image of two platforms is not named so'
[[ $(python3 "${EXTRACTOR}" attribute data-sbom-summary --id image-data-carrier "${PAGE}") == '{"apk":3,"total":3}' ]] \
  || fail 'the image of a container without variants does not reach the page script'

PAGE="${SITE_DIR}/container/fixture-detail-summary-no-changes/index.html"
assert_says "$(page_text --within changelog-empty)" 'No package changed.'
PAGE="${SITE_DIR}/container/fixture-no-security-evidence/index.html"
assert_says "$(page_text --within changelog-empty)" 'are unknown'
assert_silent "$(page_text)" 'gh attestation verify'

# What the style sheet hides: a panel that has a sentence for the reader stays visible,
# and a panel that would open on nothing does not.
python3 - "${SITE_DIR}" <<'PY' || fail 'the style sheet hides or shows the wrong panels'
import pathlib
import re
import sys

import bs4
import soupsieve

site = pathlib.Path(sys.argv[1])
style = re.sub(r"/\*.*?\*/", "", (site / "assets/css/container-detail.css").read_text(encoding="utf-8"), flags=re.S)
# The rules that hide elements; one for a pseudo-element hides a part of an element only
hiding = [selector.strip() for selector, body in re.findall(r"([^{}]+)\{([^{}]*)\}", style)
          if re.search(r"(^|;)\s*display:\s*none\s*(;|$)", body) and "::" not in selector]


def panels(container):
    page = bs4.BeautifulSoup((site / "container" / container / "index.html").read_text(encoding="utf-8"), "html5lib")
    # NOSTRICT: like a browser, accept more than one step inside :has()
    hidden = [element for selector in hiding + ["details[hidden]"]
              for element in soupsieve.select(selector, page, flags=soupsieve.NOSTRICT)]
    return [not any(panel is element for element in hidden)
            for title in ("Package summary", "Recent changes", "Build history")
            for panel in page.select("details.disclosure")
            if panel.select_one(".disclosure__title").get_text(strip=True) == title]


expected = {
    # no signed package list, unknown changes, no history
    "fixture-no-security-evidence": [True, True, False],
    # packages and history wait for the page script; no package changed
    "fixture-detail-summary-no-changes": [False, True, False],
    # packages, changes and history all wait for the page script
    "fixture-detail-summary-metrics": [False, False, False],
}
actual = {container: panels(container) for container in expected}
if actual != expected:
    sys.exit(f"panels shown: {actual} instead of {expected}")
PY

DASHBOARD_PAGE="${SITE_DIR}/index.html"
PAGE=${DASHBOARD_PAGE}
[[ -f "${DASHBOARD_PAGE}" && -s "${DASHBOARD_PAGE}" ]] || fail 'container fixture dashboard must be a non-empty regular file'

dashboard_card_count=$(python3 "${EXTRACTOR}" count --class container-card "${DASHBOARD_PAGE}") \
  || fail 'could not count dashboard container cards'
[[ ${dashboard_card_count} -eq 3 ]] \
  || fail "expected three dashboard container cards; found ${dashboard_card_count}"

# Each card by itself: its HTML, and its elements for the scripts of the page.
cards=$(mktemp -d)
trap 'rm -rf -- "${cards}"' EXIT
python3 - "${DASHBOARD_PAGE}" "${cards}" <<'PY' || fail 'could not read the rendered cards'
import json
import pathlib
import sys

import html5lib

page = html5lib.parse(open(sys.argv[1], "rb"), namespaceHTMLElements=False)
cards = [e for e in page.iter("details") if "container-card" in e.get("class", "").split()]


def node(element):
    return {"attributes": dict(element.attrib), "text": " ".join("".join(element.itertext()).split()),
            "children": [node(c) for c in element if isinstance(c.tag, str)]}


for card in cards:
    (pathlib.Path(sys.argv[2]) / (card.get("data-container") + ".html")).write_text(
        html5lib.serialize(card, omit_optional_tags=False, quote_attr_values="always"), encoding="utf-8")
(pathlib.Path(sys.argv[2]) / "all.json").write_text(json.dumps([node(card) for card in cards]), encoding="utf-8")
PY
grep -Fq '<p>Publication information is unavailable; no pull reference is shown.</p>' "${cards}/fixture-dashboard-unknown.html" \
  || fail 'a card without variants does not say that its publication is unknown'
# The same sentence for a tag that is absent and for a card without any known tag.
grep -Fq '>No published image is known for this tag; no pull reference is shown.</p>' "${cards}/fixture-dashboard-unpublished.html" \
  || fail 'a card whose current version has no known image does not say so'
CARD=${cards}/fixture-dashboard-invalid-security-evidence.html

dashboard_trivy_state=$(python3 "${EXTRACTOR}" attribute data-severity --class trust-badge--trivy "${CARD}") \
  || fail 'could not read dashboard Trivy badge state'
[[ ${dashboard_trivy_state} == not-recorded ]] \
  || fail "dashboard Trivy badge is not marked not-recorded; found ${dashboard_trivy_state}"

dashboard_trivy_label=$(python3 "${EXTRACTOR}" attribute aria-label --class trust-badge--trivy "${CARD}") \
  || fail 'could not read dashboard Trivy badge wording'
[[ ${dashboard_trivy_label} == 'Security evidence is not recorded for this image' ]] \
  || fail "dashboard Trivy badge does not say security evidence is not recorded; found ${dashboard_trivy_label}"

# Before a variant is chosen, the card is about the image of the current version,
# and its first variant is another image.
card_attribute() { # <attribute> <class>
  python3 "${EXTRACTOR}" attribute "$1" --class "$2" "${CARD}" \
    || fail "could not read $1 of $2 on the card"
}
[[ $(card_attribute href trust-badge--sbom) == https://github.com/oorabona/docker-containers/attestations/42 ]] \
  || fail 'the SBOM badge of the card is not that of the current version'
[[ $(card_attribute aria-label trust-badge--multi-arch) == 'Platforms of fixture-dashboard-invalid-security-evidence:bogus-dashboard-alpine: amd64' ]] \
  || fail 'the platforms of the card are not those of the current version'
[[ $(card_attribute value pull-input) == 'docker pull ghcr.io/oorabona/fixture-dashboard-invalid-security-evidence:bogus-dashboard-alpine' ]] \
  || fail 'the pull command of the card is not that of the current version'
[[ $(card_attribute data-default-tag pull-section) == bogus-dashboard-alpine ]] \
  || fail 'the script of the card starts from another tag'
[[ $(card_attribute data-tag selected) == bogus-dashboard-alpine && $(card_attribute aria-pressed selected) == true ]] \
  || fail 'the variant selected on the card is not that of the current version'

# The scripts of the page, on the cards as they are rendered: a variant that is not
# published gives no command, and a published one gives its own.
node - "${SITE_DIR}/assets/js" "${cards}/all.json" <<'NODE' || fail 'the card gives a wrong command when a variant is chosen'
const assert = require('assert');
const fs = require('fs');

class Element {
  constructor(tree, parent) {
    this.attributes = tree.attributes;
    this.parent = parent;
    this.children = tree.children.map((child) => new Element(child, this));
    this.hidden = 'hidden' in tree.attributes;
    this.value = tree.attributes.value;
    this.textContent = tree.text;
    this.title = tree.attributes.title;
    this.style = { display: (tree.attributes.style || '').includes('display: none') ? 'none' : '' };
    this.listeners = {};
    this.dataset = {};
    for (const [name, value] of Object.entries(tree.attributes)) {
      if (name.startsWith('data-')) {
        this.dataset[name.slice(5).replace(/-(.)/g, (_, letter) => letter.toUpperCase())] = value;
      }
    }
    const classes = new Set((tree.attributes.class || '').split(/\s+/));
    this.classList = {
      contains: (name) => classes.has(name),
      add: (...names) => names.forEach((name) => classes.add(name)),
      remove: (...names) => names.forEach((name) => classes.delete(name)),
      toggle: (name, on) => (on ? classes.add(name) : classes.delete(name))
    };
  }
  // One compound of classes and attributes, which is all that the script asks.
  matches(selector) {
    return selector.split(',').some((part) => {
      const names = part.match(/\.[\w-]+/g) || [];
      const asked = [...part.matchAll(/\[([\w-]+)(?:\^?="([^"]*)")?\]/g)];
      return (names.length || asked.length)
        && names.every((name) => this.classList.contains(name.slice(1)))
        && asked.every(([, name, value]) => name in this.attributes
          && (value === undefined || this.attributes[name].startsWith(value)));
    });
  }
  querySelectorAll(selector) {
    return this.children.flatMap((child) =>
      [...(child.matches(selector) ? [child] : []), ...child.querySelectorAll(selector)]);
  }
  querySelector(selector) { return this.querySelectorAll(selector)[0] || null; }
  closest(selector) { return this.matches(selector) ? this : this.parent && this.parent.closest(selector); }
  setAttribute(name, value) { this.attributes[name] = value; }
  getAttribute(name) { return this.attributes[name] ?? null; }
  removeAttribute(name) { delete this.attributes[name]; }
  addEventListener(name, listener) { this.listeners[name] = listener; }
  appendChild() {}
  dispatchEvent(event) { if (this.listeners[event.type]) this.listeners[event.type].call(this, event); }
}

const page = new Element({ attributes: {}, children: JSON.parse(fs.readFileSync(process.argv[3], 'utf8')) }, null);
// Without JavaScript, the card has its command or the message too.
assert.deepStrictEqual(
  page.querySelectorAll('.pull-section').map((section) =>
    [section.querySelector('.pull-input-group').hidden, section.querySelector('.pull-unpublished').hidden]),
  [[false, true], [true, false]]);
const listeners = {};
page.addEventListener = (name, listener) => { (listeners[name] ||= []).push(listener); };
page.getElementById = (id) => page.querySelector('[id="' + id + '"]');
page.createElement = () => new Element({ attributes: {}, children: [] }, null);
global.document = page;
global.localStorage = { getItem: () => null, setItem() {} };
global.CustomEvent = class { constructor(type, options) { this.type = type; this.detail = options.detail; } };
// The badges of a card are the component of the page, on the elements rendered.
global.HTMLElement = class {};
global.customElements = { define: (name, TrustStrip) => page.querySelectorAll('.container-card').forEach((card) => {
  const badges = new TrustStrip();
  badges.closest = (selector) => card.closest(selector);
  badges.querySelector = (selector) => card.querySelector(selector);
  badges.connectedCallback();
}) };
for (const script of ['phase-b-variant-payload.js', 'components/trust-strip.js', 'dashboard.js']) {
  (0, eval)(fs.readFileSync(process.argv[2] + '/' + script, 'utf8'));
}
(listeners.DOMContentLoaded || []).forEach((listener) => listener({}));

function choose(tag) {
  const variant = page.querySelectorAll('.variant-tag').find((element) => element.dataset.tag === tag);
  const listener = variant.listeners.click || ((event) => listeners.click.forEach((each) => each(event)));
  listener.call(variant, { target: variant, preventDefault() {}, stopPropagation() {} });
  assert(variant.classList.contains('selected'), tag);
}
// What a card shows: the tag of its row, its size, its platforms, and a command or the message.
function expectCard(card, tag, size, platforms, command) {
  const of = (selector) => card.querySelector(selector);
  const badge = of('.trust-badge--multi-arch');
  assert.deepStrictEqual(
    [of('.row-id-version').textContent, of('[data-meta="size-amd64"]').textContent,
      badge.style.display === 'none' ? null : [badge.title, badge.getAttribute('aria-label')],
      of('.pull-input').value, of('.pull-input-group').hidden, of('.pull-unpublished').hidden],
    [tag, size, platforms, command, command === '', command !== '']);
}
const [published, unpublished] = page.querySelectorAll('.container-card');
const image = 'docker pull ghcr.io/oorabona/fixture-dashboard-invalid-security-evidence:';
const onePlatform = ['Platforms: amd64', 'Platforms: AMD64'];
const twoPlatforms = ['Multi-arch manifest: amd64, arm64', 'Multi-arch: AMD64, ARM64'];
expectCard(published, 'bogus-dashboard-alpine', '4.0MB', ["View this image's platforms on GHCR",
  'Platforms of fixture-dashboard-invalid-security-evidence:bogus-dashboard-alpine: amd64'], image + 'bogus-dashboard-alpine');
choose('bogus-dashboard-full');
expectCard(published, 'bogus-dashboard-full', '2.0MB', twoPlatforms, image + 'bogus-dashboard-full');
choose('bogus-dashboard-absent');
expectCard(published, 'bogus-dashboard-absent', '—', null, '');
choose('bogus-dashboard-alpine');
expectCard(published, 'bogus-dashboard-alpine', '4.0MB', onePlatform, image + 'bogus-dashboard-alpine');

// The current version is not published: no command until a published variant is chosen.
const other = 'docker pull ghcr.io/oorabona/fixture-dashboard-unpublished:';
expectCard(unpublished, '10.0', '—', null, '');
choose('9.0-windows');
expectCard(unpublished, '9.0-windows', '5.0MB', onePlatform, other + '9.0-windows');
choose('9.0-linux');
expectCard(unpublished, '9.0-linux', '6.0MB', twoPlatforms, other + '9.0-linux');
NODE

dashboard_text=$(python3 "${EXTRACTOR}" text "${DASHBOARD_PAGE}") \
  || fail 'could not extract dashboard text'
[[ ${dashboard_text} == *'Hub 328.7K · GHCR 434.3K '* ]] \
  || fail 'dashboard page does not contain both download counts'
[[ ${dashboard_text} == *'GHCR 434.3K 4.0MB '* ]] \
  || fail 'the card does not show the size of the container'
assert_says "${dashboard_text}" 'for an image that has a signed SBOM, its packages and the command that checks the signature'
assert_silent "${dashboard_text,,}" 'build commit'
# Not every image is signed: the title of the catalogue does not say so.
assert_silent "$(page_text --within dashboard-hero-title)" 'signed'
if grep -Eq '🛡[[:space:]]*[0-9]' <<<"${dashboard_text}"; then
  classify_grep_status 0 'dashboard Trivy badge renders a severity count for an unrecognized evidence source' absent
else
  classify_grep_status $? 'could not check dashboard Trivy badge for a severity count' absent
fi

PAGE="${SITE_DIR}/verify-images/index.html"
[[ $(python3 "${EXTRACTOR}" attribute data-copy --id verify-example "${PAGE}") == 'gh attestation verify oci://ghcr.io/oorabona/fixture-dashboard-invalid-security-evidence@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc --repo oorabona/docker-containers --predicate-type https://spdx.dev/Document/v2.3' ]] \
  || fail 'the example of the guide is not the command of a published image'

PAGE="${SITE_DIR}/container/fixture-contract-invalid-security-evidence/index.html"
selected_provenance_tag=$(python3 "${EXTRACTOR}" attribute data-variant-tag --class provenance "${PAGE}") \
  || fail 'could not read selected invalid-source provenance tag'
[[ ${selected_provenance_tag} == bogus-source-alpine ]] \
  || fail "selected invalid-source provenance does not name bogus-source-alpine; found ${selected_provenance_tag}"

selected_provenance_text=$(python3 "${EXTRACTOR}" text "${PAGE}") \
  || fail 'could not extract selected invalid-source provenance text'

set +e
selected_trivy_terms=$(grep -oF -- 'Trivy evidence' <<<"${selected_provenance_text}")
grep_status=$?
set -e
classify_grep_status "${grep_status}" 'could not find Trivy evidence in selected invalid-source provenance section'
selected_trivy_term_count=$(printf '%s\n' "${selected_trivy_terms}" | wc -l)
[[ ${selected_trivy_term_count} -eq 1 ]] \
  || fail "expected exactly one Trivy evidence term in selected invalid-source provenance section; found ${selected_trivy_term_count}"
if grep -Eq 'Trivy evidence[[:space:]]*evidence not recorded' <<<"${selected_provenance_text}"; then
  :
else
  classify_grep_status $? 'selected invalid-source provenance term has no explicit not-recorded value'
fi

# Variants a version does not have, and the version the latest tags follow.
assert_text() {
  python3 "${EXTRACTOR}" text "${PAGE}" | grep -F -- "$1" >/dev/null || fail "missing text: $1"
}

assert_class_count() {
  local count
  count=$(python3 "${EXTRACTOR}" count --class "$1" "${PAGE}") || fail "could not count class $1"
  [[ ${count} -eq $2 ]] || fail "expected $2 element(s) of class $1; found ${count}"
}

PAGE="${SITE_DIR}/container/postgres/index.html"
assert_class_count variants-unavailable 1
assert_class_count version-latest 1
assert_text '18 latest'
assert_text 'Not available for 19:'
assert_text 'timeseries, full: First reason.'
assert_text 'distributed: Second reason.'
assert_text 'full Not available. First reason.'
assert_text 'distributed Not available. Second reason.'

PAGE="${SITE_DIR}/index.html"
assert_class_count variants-unavailable 1
assert_class_count version-latest 1
assert_text 'bogus-dashboard latest'
assert_text 'Not available for newer-major:'
assert_text 'timeseries, full: First reason.'

echo 'PASS: container page fixture assertions'
