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
        clean_clip_payload = json.loads(clean_clip_res["content"][0]["text"])
        assert not clean_clip_res.get("isError") and clean_clip_payload["status"] == "pending", clean_clip_res
        assert len(clean_clip_payload["due_items"]) == 1 and "Overdue test reminder" in clean_clip_payload["due_items"][0]["line"], clean_clip_payload

        # End-to-end IT Voice scenario: 2 items at/past due date surfaced across ALL project read/write tools + due_items_blocking gate
        it_voice = root / "it-voice"
        (it_voice / "sections").mkdir(parents=True)
        (it_voice / "inbox").mkdir(parents=True)
        (it_voice / "archive").mkdir(parents=True)
        (it_voice / "files").mkdir(parents=True)
        due_line_a = r"- **Lift temporary AV exclusions [due: 2000-01-01]:** Remove \\?\C:\Windows\System32\hpatchmonTask.cmd + " + ("Uuid9e5f790c " * 40) + "after VDF rollout"
        due_line_b = "- **Hatz M365 Model Switch** <!-- due: 2000-01-02 -->: Pin fast model"
        review_line_c = "- **Monthly SLA check-in [review: 2000-01-03]:** Non-blocking review"
        (it_voice / "sections/overview.md").write_text("# Overview\n\nIT Voice MSP operations.\n")
        (it_voice / "sections/open-questions.md").write_text(f"# Open Questions\n\n{due_line_a}\n{due_line_b}\n{review_line_c}\n")
        (it_voice / "sections/references.md").write_text("# References\n\n## Datto EDR\nOperational notes.\n")
        (it_voice / "project.yaml").write_text("""name: IT Voice
sections:
  - slug: overview
    title: Overview
  - slug: open-questions
    title: Open Questions
  - slug: references
    title: References
context_pack:
  budget: 800
  include: [overview]
""")
        (it_voice / "inbox/2026-12-30-ivclip01.md").write_text("""---
id: ivclip01
captured: '2026-12-30T10:00:00Z'
source_app: Datto
kind: text
tokens: 5
tokens_exact: false
---
Quarantine sample clip
""")

        # 1. list_projects surfaces due_items + blocking_due_count in JSON and alert block
        lp_res = send("tools/call", dict(name="list_projects", arguments={}), 22)
        lp_json = json.loads(lp_res["content"][0]["text"])
        iv_proj = [p for p in lp_json if p["slug"] == "it-voice"][0]
        assert iv_proj["blocking_due_count"] == 2 and len(iv_proj["due_items"]) == 3, iv_proj
        assert due_line_a in lp_res["content"][1]["text"] and due_line_b in lp_res["content"][1]["text"], lp_res

        # 2. get_context_pack surfaces due lines even when open-questions is NOT in recipe, when due_lookahead_days=-1,
        #    when budget_tokens triggers compact summary-only banner (e.g. 220), or when budget_tokens is tiny (20)
        for idx, extra_args in enumerate([{}, {"due_lookahead_days": -1}, {"budget_tokens": 220}, {"budget_tokens": 20}]):
            cp_args = dict(project="it-voice", **extra_args)
            cp_res = send("tools/call", dict(name="get_context_pack", arguments=cp_args), 230 + idx)
            cp_combined = "\n".join(b["text"] for b in cp_res["content"])
            assert due_line_a in cp_combined and due_line_b in cp_combined, (extra_args, cp_combined)

        # 3. read_section (single & batched) on `references` STILL returns `open-questions`'s due lines (with valid backslash-escaped YAML frontmatter)!
        rs_single = send("tools/call", dict(name="read_section", arguments=dict(project="it-voice", section="references")), 26)
        rs_single_all = "\n".join(b["text"] for b in rs_single["content"])
        assert r"\\\\?\\C:\\Windows\\System32\\hpatchmonTask.cmd" in rs_single["content"][0]["text"], rs_single["content"][0]["text"]
        assert due_line_b in rs_single["content"][0]["text"], rs_single
        assert due_line_a in rs_single_all and due_line_b in rs_single_all, rs_single

        rs_batch = send("tools/call", dict(name="read_section", arguments=dict(project="it-voice", sections=["references"])), 27)
        rs_batch_items = json.loads(rs_batch["content"][0]["text"])
        assert len(rs_batch_items[0]["project_due_items"]) == 3, rs_batch_items
        assert due_line_a in rs_batch["content"][1]["text"] and due_line_b in rs_batch["content"][1]["text"], rs_batch

        # 4. list_inbox, read_clip, and search (even on 0 search hits!) return both due lines
        li_res = send("tools/call", dict(name="list_inbox", arguments=dict(project="it-voice")), 28)
        assert len(json.loads(li_res["content"][0]["text"])) == 1
        assert due_line_a in li_res["content"][1]["text"] and due_line_b in li_res["content"][1]["text"], li_res

        rc_res = send("tools/call", dict(name="read_clip", arguments=dict(project="it-voice", clip_id="ivclip01")), 29)
        assert due_line_a in rc_res["content"][0]["text"] and due_line_b in rc_res["content"][0]["text"], rc_res

        sr_res = send("tools/call", dict(name="search", arguments=dict(project="it-voice", query="NONEXISTENT_QUERY_XYZ")), 30)
        assert json.loads(sr_res["content"][0]["text"]) == []
        assert due_line_a in sr_res["content"][1]["text"] and due_line_b in sr_res["content"][1]["text"], sr_res

        # Empty string project="" on search behaves cleanly rather than failing project identifier validation
        sr_empty_proj = send("tools/call", dict(name="search", arguments=dict(project="", query="UNIQUE_BETA_TERM")), 301)
        assert not sr_empty_proj.get("isError") and len(json.loads(sr_empty_proj["content"][0]["text"])) == 1, sr_empty_proj

        # Even failed read/write calls targeting `it-voice` still deliver both due lines so the agent is notified immediately
        err_read = send("tools/call", dict(name="read_section", arguments=dict(project="it-voice", section="missing-sec")), 302)
        err_read_all = "\n".join(b["text"] for b in err_read["content"])
        assert err_read["isError"] and due_line_a in err_read_all and due_line_b in err_read_all, err_read

        # 5. add_clip stays open (never blocked) while returning due_items & due_alert
        iv_clip_res = send("tools/call", dict(name="add_clip", arguments=dict(project="it-voice", text="Urgent ticket note")), 31)
        iv_clip_json = json.loads(iv_clip_res["content"][0]["text"])
        assert not iv_clip_res.get("isError") and iv_clip_json["status"] == "pending", iv_clip_res
        assert len(iv_clip_json["due_items"]) == 3 and due_line_a in iv_clip_json["due_alert"] and due_line_b in iv_clip_json["due_alert"], iv_clip_json

        # 6. propose_changes hard-rejects unrelated section writes with `due_items_blocking` (including exact lines & base_version)
        iv_ref_ver = [s["base_version"] for s in iv_proj["sections"] if s["slug"] == "references"][0]
        blocked_res = send("tools/call", dict(
            name="propose_changes",
            arguments=dict(
                project="it-voice",
                reason="Update Datto EDR notes while overdue",
                ops=[dict(op="update_section", section="references", base_version=iv_ref_ver, append="- Unrelated note")]
            )
        ), 32)
        blocked_json = json.loads(blocked_res["content"][0]["text"])
        assert blocked_res["isError"] and blocked_json["status"] == "due_items_blocking", blocked_res
        assert [d["line"] for d in blocked_json["blocking_due_items"]] == [due_line_a, due_line_b], blocked_json
        oq_ver = blocked_json["section_versions"]["open-questions"]
        assert len(oq_ver) == 8 and all(d["base_version"] == oq_ver for d in blocked_json["blocking_due_items"]), blocked_json

        # Stale propose_changes on an overdue project includes blocking_due_items alongside conflict
        stale_iv = json.loads(send("tools/call", dict(
            name="propose_changes",
            arguments=dict(
                project="it-voice",
                reason="Stale edit on overdue project",
                ops=[dict(op="update_section", section="references", base_version="00000000", append="- Stale")]
            )
        ), 321)["content"][0]["text"])
        assert stale_iv["status"] == "stale" and len(stale_iv["blocking_due_items"]) == 2, stale_iv

        # Deleting `section:open-questions` or sneaking unrelated lines into `open-questions` while resolving 1 of 2 items is also rejected with due_items_blocking
        del_blk = send("tools/call", dict(
            name="propose_changes",
            arguments=dict(
                project="it-voice",
                reason="Attempt to delete blocking section",
                ops=[dict(op="delete", target="section:open-questions", base_version=oq_ver)]
            )
        ), 322)
        assert del_blk["isError"] and json.loads(del_blk["content"][0]["text"])["status"] == "due_items_blocking", del_blk

        sneak_blk = send("tools/call", dict(
            name="propose_changes",
            arguments=dict(
                project="it-voice",
                reason="Resolve 1 of 2 items while appending unrelated prose to same section",
                ops=[dict(
                    op="update_section",
                    section="open-questions",
                    base_version=oq_ver,
                    edits=[dict(find=due_line_a, replace="- [x] Resolved first item\n- Sneaky unrelated bullet")]
                )]
            )
        ), 323)
        assert sneak_blk["isError"] and json.loads(sneak_blk["content"][0]["text"])["status"] == "due_items_blocking", sneak_blk

        # 7. propose_changes with allow_overdue_write=True queues as pending and persists allow_overdue_write in request JSON
        assert "allow_overdue_write" in propose_tool["inputSchema"]["properties"], propose_tool
        ovr_res = send("tools/call", dict(
            name="propose_changes",
            arguments=dict(
                project="it-voice",
                reason="User-approved override",
                allow_overdue_write=True,
                ops=[dict(op="update_section", section="references", base_version=iv_ref_ver, append="- Override note")]
            )
        ), 33)
        ovr_json = json.loads(ovr_res["content"][0]["text"])
        assert not ovr_res.get("isError") and ovr_json["status"] == "pending", ovr_res
        req_on_disk = json.loads((root / f".binder/proposals/{ovr_json['proposal_id']}.request.json").read_text())
        assert req_on_disk["allow_overdue_write"] is True, req_on_disk

        # 8. propose_changes resolving the 2 blocking `due:` items (leaving overdue `review:` untouched) + updating `references` is ALLOWED!
        resolve_res = send("tools/call", dict(
            name="propose_changes",
            arguments=dict(
                project="it-voice",
                reason="Resolve both blocking due items and update references",
                ops=[
                    dict(
                        op="update_section",
                        section="open-questions",
                        base_version=oq_ver,
                        edits=[
                            dict(find=due_line_a, replace="- [x] **Lift temporary AV exclusions [due: 2000-01-01]:** Done"),
                            dict(find=due_line_b, replace="- [ ] ~~**Hatz M365 Model Switch**~~ <!-- due: 2000-01-02 -->")
                        ]
                    ),
                    dict(op="update_section", section="references", base_version=iv_ref_ver, append="- Clean update after resolving deadlines")
                ]
            )
        ), 34)
        resolve_json = json.loads(resolve_res["content"][0]["text"])
        assert not resolve_res.get("isError") and resolve_json["status"] == "pending", resolve_res

        print("PASS MCP discovery, context delivery, office extraction, validation, v2.1 enhancements, due-date enforcement, client identity and activity privacy")
    finally:
        server.terminate()
        server.wait(timeout=5)
