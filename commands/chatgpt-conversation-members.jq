# Match the offline ChatGPTExporter reader's ZIP member naming rule.
# A matching name is a discovery lead. The content still needs verification.
select(.path | type == "string")
| select(.path | split("/") | last | test("^conversations(?:[-_][0-9]+)?\\.json$"; "i"))
