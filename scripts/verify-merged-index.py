"""Verify platforms and attestation manifests of an OCI image index.

Used by .github/workflows/publish.yml to:
1. Extract and validate each per-arch image manifest digest from the per-arch
   OCI index produced by BuildKit (--extract-image-digest --platform <os/arch>).
2. Assert that an OCI image index contains the exact expected platform image
   manifests and exactly one BuildKit attestation manifest per platform
   referencing that platform's image manifest digest, and optionally assert
   per-platform SLSA provenance and SBOM predicates inside each attestation
   manifest payload (--attestation DIGEST=PATH --require-provenance --require-sbom).
"""

import argparse
import json
from pathlib import Path
import re
import sys


DIGEST_RE = re.compile(r"^sha256:[0-9a-f]{64}$")
PLATFORM_RE = re.compile(r"^[a-z0-9._-]+/[a-z0-9._-]+(?:/[a-z0-9._-]+)?$")

ATTESTATION_REF_TYPE_KEY = "vnd.docker.reference.type"
ATTESTATION_REF_DIGEST_KEY = "vnd.docker.reference.digest"
ATTESTATION_REF_TYPE_VALUE = "attestation-manifest"
PREDICATE_TYPE_KEY = "in-toto.io/predicate-type"

PROVENANCE_PREDICATE_MARKERS = ("slsa.dev/provenance",)
SBOM_PREDICATE_MARKERS = ("spdx.dev/document", "cyclonedx.org/bom")

VALID_INDEX_MEDIA_TYPES = frozenset(
    {
        "application/vnd.oci.image.index.v1+json",
        "application/vnd.docker.distribution.manifest.list.v2+json",
    }
)
VALID_MANIFEST_MEDIA_TYPES = frozenset(
    {
        "application/vnd.oci.image.manifest.v1+json",
        "application/vnd.docker.distribution.manifest.v2+json",
    }
)


def normalize_platform(label):
    cleaned = label.strip().lower()
    if not PLATFORM_RE.match(cleaned):
        raise ValueError(
            f"invalid platform {label!r} (expected os/arch or os/arch/variant)"
        )
    if cleaned == "linux/arm64/v8":
        return "linux/arm64"
    return cleaned


def parse_expectation(raw):
    if "=" in raw:
        platform_part, digest_part = raw.split("=", 1)
        platform = normalize_platform(platform_part)
        digest = digest_part.strip()
        if not DIGEST_RE.match(digest):
            raise ValueError(
                f"invalid expected digest for {platform}: {digest!r} "
                "(expected sha256:<64 lowercase hex chars>)"
            )
        return platform, digest
    return normalize_platform(raw), None


def parse_attestation_arg(raw):
    if "=" not in raw:
        raise ValueError(f"--attestation expects DIGEST=PATH, got {raw!r}")
    digest_part, path_part = raw.split("=", 1)
    digest = digest_part.strip()
    if not DIGEST_RE.match(digest):
        raise ValueError(f"invalid attestation digest in --attestation: {digest!r}")
    if not path_part.strip():
        raise ValueError(f"missing attestation file path for {digest}")
    return digest, path_part


def _normalize_expected_platforms(expected_platforms):
    if not expected_platforms:
        raise ValueError("expected_platforms must contain at least one platform")
    normalized = {}
    seen_digests = {}
    for raw_plat, expected_digest in expected_platforms.items():
        plat = normalize_platform(raw_plat)
        if plat in normalized:
            raise ValueError(f"duplicate expected platform: {plat}")
        if expected_digest is not None:
            if not DIGEST_RE.match(expected_digest):
                raise ValueError(f"invalid expected digest for {plat}: {expected_digest!r}")
            if expected_digest in seen_digests:
                raise ValueError(
                    f"expected digests must be distinct across platforms "
                    f"({seen_digests[expected_digest]} and {plat} share {expected_digest})"
                )
            seen_digests[expected_digest] = plat
        normalized[plat] = expected_digest
    return normalized


def _read_platform_fields(desc, idx, digest, errors):
    plat = desc.get("platform")
    if not isinstance(plat, dict):
        errors.append(f"manifest entry #{idx} ({digest}) is missing a platform object")
        return None
    os_name = plat.get("os")
    arch = plat.get("architecture")
    variant = plat.get("variant")
    if not isinstance(os_name, str) or not os_name.strip():
        errors.append(f"manifest entry #{idx} ({digest}) has missing or invalid platform.os")
        return None
    if not isinstance(arch, str) or not arch.strip():
        errors.append(
            f"manifest entry #{idx} ({digest}) has missing or invalid platform.architecture"
        )
        return None
    if variant is not None and not isinstance(variant, str):
        errors.append(f"manifest entry #{idx} ({digest}) has invalid platform.variant")
        return None
    os_clean = os_name.strip().lower()
    arch_clean = arch.strip().lower()
    variant_clean = variant.strip().lower() if isinstance(variant, str) else ""
    label = f"{os_clean}/{arch_clean}/{variant_clean}" if variant_clean else f"{os_clean}/{arch_clean}"
    return os_clean, arch_clean, variant_clean, label


def _classify_manifest_entries(entries, errors):
    image_manifests = {}
    attestation_entries = []
    seen_att_digests = set()

    for idx, desc in enumerate(entries):
        if not isinstance(desc, dict):
            errors.append(f"manifest entry #{idx} must be a JSON object")
            continue

        digest = desc.get("digest")
        if not isinstance(digest, str) or not DIGEST_RE.match(digest):
            errors.append(f"manifest entry #{idx} has invalid sha256 digest: {digest!r}")
            continue

        media_type = desc.get("mediaType")
        if not isinstance(media_type, str) or media_type not in VALID_MANIFEST_MEDIA_TYPES:
            errors.append(
                f"manifest entry #{idx} ({digest}) has unsupported mediaType: {media_type!r}"
            )
            continue

        raw_annotations = desc.get("annotations")
        if raw_annotations is None:
            annotations = {}
        elif isinstance(raw_annotations, dict):
            annotations = raw_annotations
        else:
            errors.append(f"manifest entry #{idx} ({digest}) has non-object annotations")
            continue

        plat_fields = _read_platform_fields(desc, idx, digest, errors)
        if plat_fields is None:
            continue
        os_clean, arch_clean, variant_clean, raw_label = plat_fields

        ref_type = annotations.get(ATTESTATION_REF_TYPE_KEY)
        if ref_type is not None and not isinstance(ref_type, str):
            errors.append(
                f"manifest entry #{idx} ({digest}) has non-string {ATTESTATION_REF_TYPE_KEY}"
            )
            continue

        is_att_type = ref_type == ATTESTATION_REF_TYPE_VALUE
        is_unknown_plat = (
            os_clean == "unknown" and arch_clean == "unknown" and not variant_clean
        )

        if is_att_type and is_unknown_plat:
            subject = annotations.get(ATTESTATION_REF_DIGEST_KEY)
            if not isinstance(subject, str) or not DIGEST_RE.match(subject):
                errors.append(
                    f"attestation manifest {digest} has invalid "
                    f"{ATTESTATION_REF_DIGEST_KEY}: {subject!r}"
                )
                continue
            if subject == digest:
                errors.append(
                    f"attestation manifest {digest} references itself as subject digest"
                )
                continue
            if digest in seen_att_digests:
                errors.append(f"duplicate attestation manifest descriptor digest: {digest}")
            seen_att_digests.add(digest)
            attestation_entries.append((digest, subject))
            continue

        if is_att_type:
            errors.append(
                f"attestation manifest {digest} must declare platform unknown/unknown, "
                f"got {raw_label}"
            )
            continue

        if is_unknown_plat:
            errors.append(
                f"unknown/unknown manifest {digest} has unexpected "
                f"{ATTESTATION_REF_TYPE_KEY}: {ref_type!r}"
            )
            continue

        if ref_type:
            errors.append(
                f"manifest {digest} ({raw_label}) has unsupported "
                f"{ATTESTATION_REF_TYPE_KEY}: {ref_type!r}"
            )
            continue

        if os_clean == "unknown" or arch_clean == "unknown":
            errors.append(f"manifest {digest} has invalid unknown platform {raw_label}")
            continue

        try:
            norm_label = normalize_platform(raw_label)
        except ValueError as exc:
            errors.append(f"manifest {digest}: {exc}")
            continue

        if norm_label in image_manifests:
            errors.append(
                f"duplicate image manifest for platform {norm_label}: "
                f"{image_manifests[norm_label]} and {digest}"
            )
            continue
        image_manifests[norm_label] = digest

    return image_manifests, attestation_entries


def _check_platforms(normalized_expected, image_manifests, errors):
    for plat in normalized_expected:
        if plat not in image_manifests:
            errors.append(f"missing image manifest for platform {plat}")

    for plat, digest in image_manifests.items():
        if plat not in normalized_expected:
            errors.append(f"unexpected image manifest for platform {plat} ({digest})")

    for plat, expected_digest in normalized_expected.items():
        if expected_digest is not None and plat in image_manifests:
            actual_digest = image_manifests[plat]
            if actual_digest != expected_digest:
                errors.append(
                    f"image manifest digest mismatch for platform {plat}: "
                    f"expected {expected_digest}, got {actual_digest}"
                )

    digest_to_platforms = {}
    for plat, digest in image_manifests.items():
        digest_to_platforms.setdefault(digest, []).append(plat)
    for digest, plats in digest_to_platforms.items():
        if len(plats) > 1:
            errors.append(
                f"multiple platforms share image manifest digest {digest}: "
                f"{', '.join(sorted(plats))}"
            )


def _check_attestations(normalized_expected, image_manifests, attestation_entries, errors):
    target_digest_to_platform = {}
    ambiguous_targets = set()
    for plat, expected_digest in normalized_expected.items():
        target = expected_digest if expected_digest is not None else image_manifests.get(plat)
        if not target:
            continue
        if target in target_digest_to_platform:
            ambiguous_targets.add(target)
        else:
            target_digest_to_platform[target] = plat

    attestations_by_platform = {plat: [] for plat in normalized_expected}
    for att_digest, subject in attestation_entries:
        if subject in ambiguous_targets:
            errors.append(
                f"attestation manifest {att_digest} references ambiguous shared subject {subject}"
            )
            continue
        plat = target_digest_to_platform.get(subject)
        if plat is None:
            errors.append(
                f"attestation manifest {att_digest} references unexpected subject digest {subject}"
            )
            continue
        attestations_by_platform[plat].append(att_digest)

    verified = {}
    for plat, expected_digest in normalized_expected.items():
        target = expected_digest if expected_digest is not None else image_manifests.get(plat)
        if not target:
            continue
        matched = attestations_by_platform[plat]
        if len(matched) == 0:
            errors.append(
                f"missing attestation manifest for platform {plat} (expected subject {target})"
            )
        elif len(matched) > 1:
            errors.append(
                f"duplicate attestation manifests for platform {plat} "
                f"(subject {target}): found {len(matched)} ({', '.join(matched)}), expected 1"
            )
        else:
            verified[plat] = matched[0]
    return verified


def _extract_attestation_predicates(plat, att_digest, target_digest, att_doc, errors):
    if not isinstance(att_doc, dict):
        errors.append(
            f"platform {plat} attestation manifest {att_digest} payload must be a JSON object"
        )
        return []

    sv = att_doc.get("schemaVersion")
    if isinstance(sv, bool) or sv != 2:
        errors.append(
            f"platform {plat} attestation manifest {att_digest} has unsupported schemaVersion: {sv!r}"
        )

    mt = att_doc.get("mediaType")
    if not isinstance(mt, str) or mt not in VALID_MANIFEST_MEDIA_TYPES:
        errors.append(
            f"platform {plat} attestation manifest {att_digest} has unsupported mediaType: {mt!r}"
        )

    if "subject" in att_doc and att_doc["subject"] is not None:
        subj = att_doc["subject"]
        subj_digest = subj.get("digest") if isinstance(subj, dict) else None
        if subj_digest != target_digest:
            errors.append(
                f"platform {plat} attestation manifest {att_digest} subject.digest "
                f"mismatch: expected {target_digest}, got {subj_digest!r}"
            )

    layers = att_doc.get("layers")
    if not isinstance(layers, list):
        errors.append(
            f"platform {plat} attestation manifest {att_digest} is missing layers list"
        )
        return []

    predicates = []
    for layer_idx, layer in enumerate(layers):
        if not isinstance(layer, dict):
            errors.append(
                f"platform {plat} attestation manifest {att_digest} layer #{layer_idx} "
                "must be a JSON object"
            )
            continue
        ann = layer.get("annotations")
        if ann is None:
            continue
        if not isinstance(ann, dict):
            errors.append(
                f"platform {plat} attestation manifest {att_digest} layer #{layer_idx} "
                "has non-object annotations"
            )
            continue
        pred = ann.get(PREDICATE_TYPE_KEY)
        if isinstance(pred, str) and pred.strip():
            predicates.append(pred.strip())
    return predicates


def _check_attestation_payloads(
    normalized_expected,
    image_manifests,
    verified_attestations,
    attestation_manifests,
    require_provenance,
    require_sbom,
    errors,
):
    if attestation_manifests is None and not (require_provenance or require_sbom):
        return {}

    payload_map = attestation_manifests or {}
    verified_predicates = {}
    for plat, expected_digest in normalized_expected.items():
        att_digest = verified_attestations.get(plat)
        target = expected_digest if expected_digest is not None else image_manifests.get(plat)
        if not att_digest or not target:
            continue
        if att_digest not in payload_map:
            errors.append(
                f"missing attestation manifest payload for platform {plat} ({att_digest})"
            )
            continue
        preds = _extract_attestation_predicates(
            plat, att_digest, target, payload_map[att_digest], errors
        )
        verified_predicates[plat] = sorted(set(preds))
        lower_preds = [p.lower() for p in preds]
        has_prov = any(
            marker in lp for lp in lower_preds for marker in PROVENANCE_PREDICATE_MARKERS
        )
        has_sbom = any(
            marker in lp for lp in lower_preds for marker in SBOM_PREDICATE_MARKERS
        )
        if require_provenance and not has_prov:
            errors.append(
                f"platform {plat} attestation manifest {att_digest} is missing "
                "SLSA provenance predicate"
            )
        if require_sbom and not has_sbom:
            errors.append(
                f"platform {plat} attestation manifest {att_digest} is missing "
                "SBOM predicate"
            )
    return verified_predicates


def verify_merged_index(
    index_doc,
    expected_platforms,
    attestation_manifests=None,
    require_provenance=False,
    require_sbom=False,
):
    """Validate an OCI image index against an expected platform -> digest mapping.

    `expected_platforms` maps normalized platform labels (e.g. 'linux/amd64')
    to an expected sha256 digest string, or None to accept and return any valid
    digest for that platform. When `attestation_manifests` (mapping attestation
    digest -> parsed OCI manifest JSON), `require_provenance`, or `require_sbom`
    is supplied, every platform's attestation manifest is also validated for its
    per-platform predicates.
    """
    normalized_expected = _normalize_expected_platforms(expected_platforms)
    if not isinstance(index_doc, dict):
        return {
            "ok": False,
            "platforms": {},
            "attestations": {},
            "predicates": {},
            "errors": ["OCI index payload must be a JSON object"],
        }

    errors = []
    schema_version = index_doc.get("schemaVersion")
    if isinstance(schema_version, bool) or schema_version != 2:
        errors.append(f"expected OCI index schemaVersion 2, got {schema_version!r}")

    index_media_type = index_doc.get("mediaType")
    if (
        not isinstance(index_media_type, str)
        or index_media_type not in VALID_INDEX_MEDIA_TYPES
    ):
        errors.append(f"expected OCI image index mediaType, got {index_media_type!r}")

    entries = index_doc.get("manifests")
    if not isinstance(entries, list):
        errors.append("OCI payload is not an image index (missing manifests list)")
        return {
            "ok": False,
            "platforms": {},
            "attestations": {},
            "predicates": {},
            "errors": errors,
        }

    image_manifests, attestation_entries = _classify_manifest_entries(entries, errors)
    _check_platforms(normalized_expected, image_manifests, errors)
    verified_attestations = _check_attestations(
        normalized_expected, image_manifests, attestation_entries, errors
    )
    verified_predicates = _check_attestation_payloads(
        normalized_expected,
        image_manifests,
        verified_attestations,
        attestation_manifests,
        require_provenance,
        require_sbom,
        errors,
    )

    return {
        "ok": len(errors) == 0,
        "platforms": image_manifests,
        "attestations": verified_attestations,
        "predicates": verified_predicates,
        "errors": errors,
    }


def load_index_json(index_file):
    raw = sys.stdin.read() if index_file == "-" else Path(index_file).read_text(encoding="utf-8")
    if not raw.strip():
        raise ValueError("empty OCI index input")
    return json.loads(raw)


def build_parser():
    parser = argparse.ArgumentParser(
        prog="verify-merged-index.py",
        description=(
            "Verify that an OCI image index contains the exact expected platform "
            "image manifests and exactly one attestation manifest per platform."
        ),
    )
    parser.add_argument(
        "--index-file",
        default="-",
        help="Path to raw OCI index JSON file, or '-' to read from stdin (default: '-').",
    )
    parser.add_argument(
        "--expect",
        action="append",
        default=[],
        metavar="PLATFORM[=DIGEST]",
        help=(
            "Expected platform and optional sha256 image manifest digest "
            "(repeatable, e.g. --expect linux/amd64=sha256:...)."
        ),
    )
    parser.add_argument(
        "--attestation",
        action="append",
        default=[],
        metavar="DIGEST=PATH",
        help=(
            "Raw OCI attestation manifest JSON file for DIGEST (repeatable) to "
            "verify per-platform provenance and SBOM predicates."
        ),
    )
    parser.add_argument(
        "--require-provenance",
        action="store_true",
        default=False,
        help="Fail unless every expected platform's attestation manifest includes SLSA provenance.",
    )
    parser.add_argument(
        "--require-sbom",
        action="store_true",
        default=False,
        help="Fail unless every expected platform's attestation manifest includes an SBOM.",
    )
    parser.add_argument(
        "--extract-image-digest",
        action="store_true",
        default=False,
        help=(
            "Validate a single-platform BuildKit OCI index for --platform and print "
            "its image manifest sha256 digest."
        ),
    )
    parser.add_argument(
        "--platform",
        default=None,
        help="Target platform for --extract-image-digest (e.g. linux/amd64).",
    )
    parser.add_argument(
        "--json",
        dest="as_json",
        action="store_true",
        default=False,
        help="Emit machine-readable JSON verification output.",
    )
    return parser


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)

    if args.extract_image_digest:
        if args.expect:
            parser.error("--extract-image-digest cannot be combined with --expect")
        if args.as_json:
            parser.error("--extract-image-digest cannot be combined with --json")
        if args.attestation or args.require_provenance or args.require_sbom:
            parser.error(
                "--extract-image-digest cannot be combined with --attestation, "
                "--require-provenance, or --require-sbom"
            )
        if not args.platform:
            parser.error("--extract-image-digest requires --platform")
        try:
            platform = normalize_platform(args.platform)
            index_doc = load_index_json(args.index_file)
            result = verify_merged_index(index_doc, {platform: None})
        except (OSError, ValueError, json.JSONDecodeError) as exc:
            print(f"verify-merged-index: {exc}", file=sys.stderr)
            return 2
        if not result["ok"]:
            for err in result["errors"]:
                print(f"verify-merged-index: {err}", file=sys.stderr)
            return 1
        print(result["platforms"][platform])
        return 0

    if args.platform:
        parser.error("--platform is only valid with --extract-image-digest")
    if not args.expect:
        parser.error("at least one --expect PLATFORM[=DIGEST] is required")
    if (args.require_provenance or args.require_sbom) and not args.attestation:
        parser.error("--require-provenance and --require-sbom require --attestation DIGEST=PATH")

    try:
        expected = {}
        for item in args.expect:
            plat, digest = parse_expectation(item)
            if plat in expected:
                raise ValueError(f"duplicate --expect platform: {plat}")
            expected[plat] = digest
        att_manifests = None
        if args.attestation:
            att_manifests = {}
            for pair in args.attestation:
                att_digest, att_path = parse_attestation_arg(pair)
                if att_digest in att_manifests:
                    raise ValueError(f"duplicate --attestation digest: {att_digest}")
                att_manifests[att_digest] = json.loads(
                    Path(att_path).read_text(encoding="utf-8")
                )
        index_doc = load_index_json(args.index_file)
        result = verify_merged_index(
            index_doc,
            expected,
            attestation_manifests=att_manifests,
            require_provenance=args.require_provenance,
            require_sbom=args.require_sbom,
        )
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        if args.as_json:
            print(json.dumps({"ok": False, "errors": [str(exc)]}, indent=2))
        else:
            print(f"verify-merged-index: {exc}", file=sys.stderr)
        return 2

    if args.as_json:
        print(json.dumps(result, indent=2))
        return 0 if result["ok"] else 1

    if not result["ok"]:
        for err in result["errors"]:
            print(f"verify-merged-index: {err}", file=sys.stderr)
        print(
            f"merged-index check FAILED: {len(result['errors'])} error(s)",
            file=sys.stderr,
        )
        return 1

    print(
        f"merged-index check OK: {len(result['platforms'])} platform(s) and "
        f"{len(result['attestations'])} attestation manifest(s) verified"
    )
    for plat in sorted(result["platforms"]):
        preds = result["predicates"].get(plat)
        pred_suffix = f"; predicates: {', '.join(preds)}" if preds else ""
        print(
            f"  - {plat}: {result['platforms'][plat]} "
            f"(attestation: {result['attestations'][plat]}{pred_suffix})"
        )
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, json.JSONDecodeError) as error:
        print(f"verify-merged-index: {error}", file=sys.stderr)
        sys.exit(1)
