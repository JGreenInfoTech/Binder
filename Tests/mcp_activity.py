"""Exercise Binder's stdio contract against a disposable project. Pass the helper path."""
import json
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import zipfile

with tempfile.TemporaryDirectory() as folder:
    root = Path(folder)
    project = root / "example"
    (project / "sections").mkdir(parents=True)
    (project / "inbox").mkdir(parents=True)
    (project / "archive").mkdir(parents=True)
    (project / "files").mkdir(parents=True)
    (project / "sections/overview.md").write_text("# Overview\n\nPRIVATE SECTION BODY\n\n- [due: 2000-01-02] Overdue test reminder\n")
    (project / "sections/references.md").write_text("# References\n\n## Alpha Tool\nAlpha details.\n\n## Beta Tool\nBeta details with UNIQUE_BETA_TERM.\n")
    (project / "project.yaml").write_text("""name: Example
sections:
  - slug: overview
    title: Overview
    purpose: High-level orientation
  - slug: references
    title: References
    purpose: Per-tool operational notes
context_pack:
  budget: 800
  include: [overview]
  when_to_use: Orientation
context_presets:
  Support:
    budget: 400
    include: [overview]
    when_to_use: Troubleshooting
""")
    # Create a real deflate-compressed XLSX attachment and an unsupported binary attachment.
    xlsx_path = project / "files/x1234567-sample.xlsx"
    with zipfile.ZipFile(xlsx_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("xl/workbook.xml", '<workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Pricing" r:id="rId1"/></sheets></workbook>')
        zf.writestr("xl/_rels/workbook.xml.rels", '<Relationships><Relationship Id="rId1" Target="worksheets/sheet1.xml"/></Relationships>')
        zf.writestr("xl/worksheets/sheet1.xml", '<worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>Plan</t></is></c><c r="B1" t="inlineStr"><is><t>Cost</t></is></c></row><row r="2"><c r="A2" t="inlineStr"><is><t>Pro</t></is></c><c r="B2"><v>99</v></c></row></sheetData></worksheet>')
    (project / "inbox/2026-12-15-x1234567.md").write_text("""---
id: x1234567
captured: '2026-12-15T10:00:00Z'
source_app: Finder
source_title: sample.xlsx
kind: file
file: files/x1234567-sample.xlsx
tokens: 15
tokens_exact: false
file_content_counted: true
---
Attached file: sample.xlsx
""")
    bin_path = project / "files/b1234567-raw.bin"
    bin_path.write_bytes(b"\x00\x01\x02\x03")
    (project / "archive/2026-12-15-b1234567.md").write_text("""---
id: b1234567
captured: '2026-12-15T10:00:00Z'
source_app: Finder
source_title: raw.bin
kind: file
file: files/b1234567-raw.bin
tokens: 0
tokens_exact: false
file_content_counted: false
---
Attached file: raw.bin
""")
    (project / "archive/2026-12-15-a1234567.md").write_text("""---
id: a1234567
captured: '2026-12-15T10:00:00Z'
source_app: test
kind: text
tokens: 5
tokens_exact: false
---
ARCHIVED_ONLY_TOKEN
""")
    server = subprocess.Popen([sys.argv[1], "--root", folder, "--project", "example"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

    def send(method, params, request_id=None):
        message = dict(jsonrpc="2.0", method=method, params=params)
        if request_id is not None:
            message["id"] = request_id
        server.stdin.write(json.dumps(message) + "\n")
        server.stdin.flush()
        if request_id is not None:
            assert select.select([server.stdout], [], [], 10)[0], method
            response = json.loads(server.stdout.readline())
            assert response["id"] == request_id and "result" in response, response
            return response["result"]

    try:
        send("initialize", dict(protocolVersion="2025-06-18", capabilities={},
                                clientInfo=dict(name="test-client", version="1")), 1)
        send("notifications/initialized", {})
        projects = send("tools/call", dict(name="list_projects", arguments={}), 2)
        item = json.loads(projects["content"][0]["text"])[0]
        assert item["context_pack"]["when_to_use"] == "Orientation"
        assert item["context_presets"]["Support"]["when_to_use"] == "Troubleshooting"
        assert item["sections"][0]["slug"] == "overview"
        pack = send("tools/call", dict(name="get_context_pack", arguments=dict(preset="Support")), 3)
        assert "PRIVATE SECTION BODY" in pack["content"][0]["text"]
        bad = send("tools/call", dict(name="read_section", arguments=dict(section="missing")), 4)
        assert bad["isError"]
        raw = (root / ".binder/activity.json").read_text()
        assert "PRIVATE SECTION BODY" not in raw and "missing" not in raw
        failed, context, listing = json.loads(raw)["events"]
        assert failed["failed"] and listing["tool"] == "list_projects"
        assert context["project"] == "example" and context["client"] == "test-client"
        assert context["detail"] == "Support" and context["estimatedTokens"] > 0

        # Verify deflated XLSX extraction via read_clip
        xlsx_res = send("tools/call", dict(name="read_clip", arguments=dict(clip_id="x1234567")), 5)
        xlsx_text = xlsx_res["content"][0]["text"]
        assert not xlsx_res.get("isError"), xlsx_text
        assert 'format="xlsx"' in xlsx_text and "## Sheet: Pricing" in xlsx_text and "| Pro | 99 |" in xlsx_text, xlsx_text

        # Verify unsupported binary omits phantom untrusted-clip tag
        bin_res = send("tools/call", dict(name="read_clip", arguments=dict(clip_id="b1234567")), 6)
        bin_text = bin_res["content"][0]["text"]
        assert not bin_res.get("isError") and "<untrusted-clip-" not in bin_text and "Binary attachment:" in bin_text, bin_text

        # Verify readable DecodingError on missing base_version and bad delete target
        bad_upd = send("tools/call", dict(name="propose_changes", arguments=dict(
            reason="test", ops=[dict(op="update_section", section="overview", content="x")]
        )), 7)
        assert bad_upd["isError"] and "ops[0]" in bad_upd["content"][0]["text"] and "base_version" in bad_upd["content"][0]["text"], bad_upd

        bad_del = send("tools/call", dict(name="propose_changes", arguments=dict(
            reason="test", ops=[dict(op="delete", target="bogus:foo")]
        )), 8)
        assert bad_del["isError"] and "ops[0].target" in bad_del["content"][0]["text"] and "section:" in bad_del["content"][0]["text"], bad_del

        # Verify unknown includeOverride fails cleanly
        bad_inc = send("tools/call", dict(name="get_context_pack", arguments=dict(include=["nope"])), 9)
        assert bad_inc["isError"] and "nope" in bad_inc["content"][0]["text"], bad_inc

        # Verify search include_archive parameter + heading attribution
        with_arch = json.loads(send("tools/call", dict(name="search", arguments=dict(query="ARCHIVED_ONLY_TOKEN", include_archive=True)), 10)["content"][0]["text"])
        without_arch = json.loads(send("tools/call", dict(name="search", arguments=dict(query="ARCHIVED_ONLY_TOKEN", include_archive=False)), 11)["content"][0]["text"])
        assert len(with_arch) == 1 and len(without_arch) == 0, (with_arch, without_arch)

        heading_hits = json.loads(send("tools/call", dict(name="search", arguments=dict(query="UNIQUE_BETA_TERM")), 12)["content"][0]["text"])
        assert len(heading_hits) == 1 and heading_hits[0]["heading"] == "## Beta Tool", heading_hits

        # Verify list_projects linked_to_cwd + section catalog (purpose, estimated_tokens, base_version)
        assert item["linked_to_cwd"] is True, item
        ov_sec = item["sections"][0]
        assert ov_sec["purpose"] == "High-level orientation" and ov_sec["estimated_tokens"] > 0 and len(ov_sec["base_version"]) == 8, ov_sec

        # Verify get_context_pack due banner, base_version, skip reason, H1 dedup, and include_all
        pack_text = pack["content"][0]["text"]
        assert "Due / Review Items (1):" in pack_text and "Overdue test reminder" in pack_text, pack_text
        assert f"v: `{ov_sec['base_version']}`" in pack_text and "not in recipe" in pack_text, pack_text
        assert "\n# Overview\n" not in pack_text, pack_text

        all_pack = send("tools/call", dict(name="get_context_pack", arguments=dict(include_all=True)), 13)["content"][0]["text"]
        assert "UNIQUE_BETA_TERM" in all_pack, all_pack

        # Verify read_section heading subtree, toc_only, and batched sections
        sub_read = send("tools/call", dict(name="read_section", arguments=dict(section="references", heading="Beta Tool")), 14)["content"][0]["text"]
        assert "heading: ## Beta Tool" in sub_read and "UNIQUE_BETA_TERM" in sub_read and "Alpha details" not in sub_read, sub_read

        toc_read = send("tools/call", dict(name="read_section", arguments=dict(section="references", toc_only=True)), 15)["content"][0]["text"]
        assert "toc_only: true" in toc_read and "## Alpha Tool" in toc_read and "## Beta Tool" in toc_read, toc_read

        batch_read = json.loads(send("tools/call", dict(name="read_section", arguments=dict(sections=["overview", "references#Alpha Tool"])), 16)["content"][0]["text"])
        assert len(batch_read) == 2 and batch_read[0]["section"] == "overview" and batch_read[1]["heading"] == "## Alpha Tool", batch_read

        wildcard_batch = json.loads(send("tools/call", dict(name="read_section", arguments=dict(sections=["*"])), 160)["content"][0]["text"])
        assert [s["section"] for s in wildcard_batch] == ["overview", "references"], wildcard_batch

        # Verify discriminated oneOf schema on propose_changes uses portable single-value enum discriminators
        tools_list = send("tools/list", {}, 17)["tools"]
        propose_tool = [t for t in tools_list if t["name"] == "propose_changes"][0]
        variants = propose_tool["inputSchema"]["properties"]["ops"]["items"]["oneOf"]
        assert len(variants) == 12 and all("enum" in v["properties"]["op"] and "const" not in v["properties"]["op"] for v in variants), variants

        stale_prop = json.loads(send("tools/call", dict(
            name="propose_changes",
            arguments=dict(reason="stale check", ops=[dict(op="update_section", section="overview", base_version="00000000", append="- extra")])
        ), 18)["content"][0]["text"])
        assert stale_prop["status"] == "stale" and stale_prop["conflict"]["current_base_version"] == ov_sec["base_version"], stale_prop

        fake_pat = "ghp_" + ("X9y8Z7" * 6)
        secret_res = send("tools/call", dict(
            name="add_clip",
            arguments=dict(text=f"Leaked token {fake_pat}")
        ), 19)
        secret_payload = json.loads(secret_res["content"][0]["text"])
        assert secret_res["isError"] and secret_payload["status"] == "secret_detected" and fake_pat not in secret_res["content"][0]["text"], secret_res

        # Verify add_clip scans `source` for embedded URL credentials while permitting clean env-var / Basic prose
        src_secret_res = send("tools/call", dict(
            name="add_clip",
            arguments=dict(text="Endpoint note", source="https://admin:SuperSecretPass99!@rmm.example.com/v1")
        ), 20)
        assert src_secret_res["isError"] and json.loads(src_secret_res["content"][0]["text"])["status"] == "secret_detected", src_secret_res

        clean_clip_res = send("tools/call", dict(
            name="add_clip",
            arguments=dict(text="Basic authentication/authorization uses api_key: $HATZ_API_KEY and client_secret = HATZ_CLIENT_SECRET")
        ), 21)
        assert not clean_clip_res.get("isError") and json.loads(clean_clip_res["content"][0]["text"])["status"] == "pending", clean_clip_res

        print("PASS MCP discovery, context delivery, office extraction, validation, v2.1 enhancements, client identity and activity privacy")
    finally:
        server.terminate()
        server.wait(timeout=5)
