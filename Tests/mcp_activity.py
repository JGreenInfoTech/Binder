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
    (project / "sections/overview.md").write_text("PRIVATE SECTION BODY")
    (project / "project.yaml").write_text("""name: Example
sections:
  - slug: overview
    title: Overview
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

        # Verify search include_archive parameter
        with_arch = json.loads(send("tools/call", dict(name="search", arguments=dict(query="ARCHIVED_ONLY_TOKEN", include_archive=True)), 10)["content"][0]["text"])
        without_arch = json.loads(send("tools/call", dict(name="search", arguments=dict(query="ARCHIVED_ONLY_TOKEN", include_archive=False)), 11)["content"][0]["text"])
        assert len(with_arch) == 1 and len(without_arch) == 0, (with_arch, without_arch)

        print("PASS MCP discovery, context delivery, office extraction, validation, client identity and activity privacy")
    finally:
        server.terminate()
        server.wait(timeout=5)
