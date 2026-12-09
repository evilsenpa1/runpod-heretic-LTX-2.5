#!/usr/bin/env python3
"""Добавляет LoraLoaderModelOnly внутрь сабграфа LTX-2.5.

Воркфлоу LTX-2.5 — это сабграф: UNETLoader и оба LTXVDualCFGGuider спрятаны
внутри, снаружи модели не видно. Чтобы LoRA применялась, её надо поставить
между UNETLoader и гайдерами. Скрипт делает это в копии воркфлоу, исходник
не трогает.

Использование: lora_workflow.py <src.json> <dst.json> <имя-файла-lora>
"""
import json
import sys


def main() -> int:
    if len(sys.argv) != 4:
        sys.exit("использование: lora_workflow.py <src.json> <dst.json> <lora-name>")

    src, dst, lora_name = sys.argv[1], sys.argv[2], sys.argv[3]
    with open(src, encoding="utf-8") as fh:
        wf = json.load(fh)

    changed = False
    for sg in (wf.get("definitions") or {}).get("subgraphs", []):
        nodes = sg.get("nodes", [])
        links = sg.get("links", [])
        unet = next((n for n in nodes if n.get("type") == "UNETLoader"), None)
        if unet is None:
            continue

        model_links = [
            ln for ln in links
            if ln.get("origin_id") == unet["id"] and ln.get("type") == "MODEL"
        ]
        if not model_links:
            continue

        node_id = max((n.get("id", 0) for n in nodes), default=0) + 1
        link_id = max((ln.get("id", 0) for ln in links), default=0) + 1
        max_order = max((n.get("order", 0) for n in nodes), default=0)

        lora = {
            "id": node_id,
            "type": "LoraLoaderModelOnly",
            "pos": [unet["pos"][0], unet["pos"][1] + 220],
            "size": [340, 106],
            "flags": {},
            "order": max_order + 1,
            "mode": 0,
            "inputs": [
                {"localized_name": "model", "name": "model", "type": "MODEL", "link": link_id}
            ],
            "outputs": [
                {
                    "localized_name": "MODEL",
                    "name": "MODEL",
                    "type": "MODEL",
                    "links": [ln["id"] for ln in model_links],
                }
            ],
            "properties": {"Node name for S&R": "LoraLoaderModelOnly"},
            "widgets_values": [lora_name, 1.0],
        }
        nodes.append(lora)

        # Прежние связи UNETLoader -> guider теперь идут от выхода LoRA.
        for ln in model_links:
            ln["origin_id"] = node_id
            ln["origin_slot"] = 0

        links.append(
            {
                "id": link_id,
                "origin_id": unet["id"],
                "origin_slot": 0,
                "target_id": node_id,
                "target_slot": 0,
                "type": "MODEL",
            }
        )
        unet["outputs"][0]["links"] = [link_id]
        changed = True

    if not changed:
        sys.exit("в сабграфе не найден UNETLoader с MODEL-выходом")

    with open(dst, "w", encoding="utf-8") as fh:
        json.dump(wf, fh, ensure_ascii=False)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
