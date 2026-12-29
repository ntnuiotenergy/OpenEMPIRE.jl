#!/usr/bin/env python3
"""Checks for reading Hydrogen.xlsx::InitialCapacity in convert_hydrogen_inputs.py.

Run with: python scripts/test_hydrogen_initial_capacity.py
"""
from __future__ import annotations

import csv
import tempfile
from pathlib import Path

import openpyxl

from convert_hydrogen_inputs import write_initial_capacity_tables

PERIODS = 3
HEADER = ("Nodes", "Types", "Period", "InitialCapacity")


def write_sets(target: Path) -> None:
    sets = {
        "ProductionNodes": ["Austria", "BosniaH"],
        "ReformerLocations": ["Austria", "BosniaH"],
        "ReformerPlants": ["SMR", "SMR_CCS"],
    }
    (target / "Hydrogen").mkdir(parents=True)
    for name, members in sets.items():
        (target / "Hydrogen" / f"{name}.csv").write_text(
            "\n".join([name, *members]) + "\n", encoding="utf-8"
        )


def write_workbook(source: Path, rows: list[tuple] | None) -> None:
    """Write Hydrogen.xlsx in the InternalEMPIRE layout; rows=None leaves the sheet out."""
    workbook = openpyxl.Workbook()
    workbook.active.title = "ProductionNodes"
    if rows is not None:
        sheet = workbook.create_sheet("InitialCapacity")
        sheet.append(("Source: test",))
        sheet.append(("Description: initial capacity (default: 0)",))
        sheet.append(HEADER)
        for row in rows:
            sheet.append(row)
    source.mkdir(parents=True, exist_ok=True)
    workbook.save(source / "Hydrogen.xlsx")


def read(path: Path) -> list[dict[str, str]]:
    with path.open(newline="", encoding="utf-8") as handle:
        return list(csv.DictReader(handle))


def convert(rows: list[tuple] | None) -> tuple[dict[str, object], Path]:
    root = Path(tempfile.mkdtemp())
    write_sets(root / "target")
    write_workbook(root / "source", rows)
    summary = write_initial_capacity_tables(root / "source", root / "target", PERIODS)
    return summary, root / "target" / "Hydrogen"


def expect_error(rows: list[tuple], needle: str) -> None:
    try:
        convert(rows)
    except ValueError as error:
        assert needle in str(error), f"expected {needle!r} in {error}"
        return
    raise AssertionError(f"expected an error containing {needle!r}")


def test_sheet_values_fill_zero_tables() -> None:
    summary, hydrogen = convert([
        ("Austria", "SMR", 1, 570.776),
        ("Austria", "SMR", 2, 456.621),
        ("Austria", "Electrolyzer", 1, 17.7),
        ("Bosnia H", "Electrolyzer", 2, 3.0),
        ("Bosnia H", "SMR", 1, 0),
        ("Austria", "SMR", 4, 99.0),  # beyond PERIODS: dropped by select_table
    ])
    assert summary == {"sheet_present": True, "nonzero_rows": 4}, summary

    electrolyzer = read(hydrogen / "ElectrolyzerInitialCapacity.csv")
    assert list(electrolyzer[0]) == ["Node", "Period", "electrolyzerInitialCapacity_in_MW"]
    assert len(electrolyzer) == 2 * PERIODS
    values = {(row["Node"], row["Period"]): float(row["electrolyzerInitialCapacity_in_MW"])
              for row in electrolyzer}
    assert values[("Austria", "1")] == 17.7
    assert values[("BosniaH", "2")] == 3.0, "node names are written without spaces"
    assert values[("Austria", "2")] == 0.0

    reformer = read(hydrogen / "ReformerInitialCapacity.csv")
    assert list(reformer[0]) == ["Node", "Plant_type", "Period", "reformerInitialCapacity_in_MW_H2"]
    assert len(reformer) == 2 * 2 * PERIODS
    values = {(row["Node"], row["Plant_type"], row["Period"]):
              float(row["reformerInitialCapacity_in_MW_H2"]) for row in reformer}
    assert values[("Austria", "SMR", "1")] == 570.776
    assert values[("Austria", "SMR", "2")] == 456.621
    assert values[("Austria", "SMR", "3")] == 0.0
    assert values[("Austria", "SMR_CCS", "1")] == 0.0
    assert not any(period == "4" for _, _, period in values)


def test_missing_sheet_gives_zero_tables() -> None:
    summary, hydrogen = convert(None)
    assert summary == {"sheet_present": False, "nonzero_rows": 0}, summary
    for name, column, rows in (
        ("ElectrolyzerInitialCapacity", "electrolyzerInitialCapacity_in_MW", 2 * PERIODS),
        ("ReformerInitialCapacity", "reformerInitialCapacity_in_MW_H2", 2 * 2 * PERIODS),
    ):
        table = read(hydrogen / f"{name}.csv")
        assert len(table) == rows
        assert all(float(row[column]) == 0.0 for row in table)


def test_invalid_rows_raise() -> None:
    expect_error([("Austria", "ATR", 1, 1.0)], "unknown type 'ATR'")
    expect_error([("Narnia", "Electrolyzer", 1, 1.0)], "not in ProductionNodes")
    expect_error([("Narnia", "SMR", 1, 1.0)], "not in ReformerLocations")
    expect_error(
        [("Austria", "SMR", 1, 1.0), ("Austria", "SMR", 1, 2.0)], "duplicate row"
    )
    expect_error([("Austria", "SMR", 1, -1.0)], "must be finite and >= 0")


if __name__ == "__main__":
    for name, test in list(globals().items()):
        if name.startswith("test_") and callable(test):
            test()
            print(f"PASS {name}")
