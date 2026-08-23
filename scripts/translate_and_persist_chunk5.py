import json
import subprocess
import sys

DSN = "host=127.0.0.1 port=5433 dbname=eae user=eae"
TABLE = "datasets"
TRANS_COL = "sources_translations"
LOCALE = "zh"

TRANSLATIONS = {
    "160a38d3-025c-4074-a720-479bce0ff657": "《印度学校教育关键绩效指标U-DISE元数据》，印度国家教育规划与管理学院（NIEPA），2018年5月。\n\nhttp://udise.schooleduinfo.in/Meta-Data-Final-NIEPA.pdf\n",
    "6ca4bab9-45e2-44a2-8d7c-98a13babf35c": "印度卫生管理信息系统（HMIS）卫生与家庭福利统计，印度卫生与家庭福利部（MoH&FW），2015年；来源：全国家庭健康调查第3轮（NFHS 3，2005-06）、地区级家庭健康调查第3轮（DLHS-3，2007-08）、地区级家庭健康调查第4轮（DLHS-4，2012-13）及覆盖评估调查，注：# AHS邦；# AHS，印度注册总署及人口普查专员。参考期：2009-11",
    "e3ae3be6-8733-4060-8600-06d758b6cba2": "能源与石油管理局（EPRA）",
    "33d04afa-60dd-481a-8240-8f8a22c56189": "OpenStreetMap贡献者",
    "f7b15535-86c4-42ef-89b7-555f69ddcdbe": "- Geomatica，红十字国际委员会（ICRC），国际医院联合会（IHF），人道主义OpenStreetMap团队\n\n- Maina, J., Ouma, P.O., Macharia, P.M. 等。撒哈拉以南非洲公共卫生部门管理的卫生设施空间数据库。Sci Data 6, 134 (2019)。https://doi.org/10.1038/s41597-019-0142-2 ",
    "7cbe4773-eb29-46bc-a15a-33ef35bbd37c": "印度国家卫生任务（National Health Mission），贾坎德邦（Jharkhand）卫生部门",
    "cb84c9e2-23db-4910-a487-afd11df756e4": "《印度学校教育关键绩效指标U-DISE元数据》，印度国家教育规划与管理学院（NIEPA），2018年5月\nhttp://udise.schooleduinfo.in/Meta-Data-Final-NIEPA.pdf\n",
    "08077e50-0c29-4a6f-ac5b-6bd13984e781": "UDISE+报告\nhttps://dashboard.udiseplus.gov.in/",
    "27a37dbd-134c-4bf1-8d29-a69b530bbb64": "http://cghealth.nic.in/cghealth17/Information/content/IPHS/DGHS_IPHS_CommunityHealthCentres.pdf",
    "595a0ec9-20bd-4e57-8250-bc8b07863827": "欧洲航天局（ESA），NAMRIA",
    "aa0281e7-7108-48af-849e-e20226e432b2": "Lesiv & Laso Bayas，2018",
    "e62c5c24-afaf-44c6-b922-d1e5d8354c4e": "- 联合国粮食及农业组织（FAO）\n- 赞比亚能源部",
    "031edca7-c1fb-4797-9282-606d123b5919": "《印度学校教育关键绩效指标U-DISE元数据》，印度国家教育规划与管理学院（NIEPA），2018年5月\nhttp://udise.schooleduinfo.in/Meta-Data-Final-NIEPA.pdf\n",
    "d09150ce-6152-4897-b119-5c9a37e78787": "OpenStreetMap贡献者",
    "42f7b63d-b43f-485a-9b3b-c9208bcc2cf5": "UDISE+报告\nhttps://dashboard.udiseplus.gov.in/",
    "2834ccf3-c3a0-4e7d-8b7c-06b6633e1c07": "《印度学校教育关键绩效指标U-DISE元数据》，印度国家教育规划与管理学院（NIEPA），2018年5月。\n\nhttp://udise.schooleduinfo.in/Meta-Data-Final-NIEPA.pdf\n",
    "3d7b0b7c-858e-4643-8f84-77170a7450b4": "- 联合国粮食及农业组织（FAO）\n- 赞比亚能源部",
    "19c00a05-bea8-4f99-90f2-0104543d3d36": "- 联合国粮食及农业组织（FAO）\n- 赞比亚能源部",
    "d7a42b4a-8776-407b-815e-f7f7170ba2ba": "CLUB-ER与Carbon Trust，2018",
    "8d099645-13d1-4eca-8c62-84cb3c6febbd": "卫生管理信息系统\nhttps://hmis.mohfw.gov.in/#!/standardReports",
}

def main():
    with open("/tmp/chunk-5-cached.json") as f:
        cached = json.load(f)

    missing_translated = [{"id": uid, "translated": text} for uid, text in TRANSLATIONS.items()]

    batch = cached + missing_translated

    # Verify all 50 ids from chunk are present
    with open("/tmp/eae-sources-chunks/zh/chunk-5.json") as f:
        chunk = json.load(f)
    chunk_ids = {r["id"] for r in chunk}
    batch_ids = {r["id"] for r in batch}
    if chunk_ids != batch_ids:
        print(f"ID mismatch: missing {chunk_ids - batch_ids}, extra {batch_ids - chunk_ids}", file=sys.stderr)
        sys.exit(1)

    payload = json.dumps(batch, ensure_ascii=False)
    cmd = [
        "python3", "scripts/translation_backfill_tools.py",
        "--dsn", DSN,
        "persist-batch",
        "--table", TABLE,
        "--translations-col", TRANS_COL,
        "--locale", LOCALE,
    ]
    result = subprocess.run(cmd, input=payload, capture_output=True, text=True)
    print(result.stdout)
    if result.returncode != 0:
        print(result.stderr, file=sys.stderr)
        sys.exit(1)
    if result.stderr:
        print(result.stderr, file=sys.stderr)

    # Also write the full batch for inspection
    with open("/tmp/chunk-5-batch.json", "w") as f:
        json.dump(batch, f, ensure_ascii=False, indent=2)
    print("Wrote /tmp/chunk-5-batch.json")

if __name__ == "__main__":
    main()
