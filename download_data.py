"""Скачивает около 2 ГБ статей англоязычной Wikipedia для LightRAG.

Установка зависимостей: python -m pip install huggingface_hub pyarrow tqdm
Запуск: python download_data.py
Пробный запуск: python download_data.py --size-mb 1 --output-dir data/wiki_sample
"""

import argparse
import re
from collections.abc import Generator
from contextlib import closing
from pathlib import Path
from tempfile import NamedTemporaryFile


DATASET = "wikimedia/wikipedia"
CONFIG = "20231101.en"
DEFAULT_OUTPUT_DIR = Path("data/inputs")
BYTES_PER_MB = 1_000_000
ARTICLE_FILENAME = re.compile(r"wikipedia_en_[0-9]+\.txt")


def wikipedia_articles() -> Generator[dict[str, str], None, None]:
    from huggingface_hub import HfFileSystem
    from pyarrow.parquet import ParquetFile

    filesystem = HfFileSystem()
    shards = sorted(filesystem.glob(f"datasets/{DATASET}/{CONFIG}/train-*.parquet"))
    for shard in shards:
        # Читаем синхронно, чтобы можно было сразу закрыть поток по достижении цели.
        with filesystem.open(shard, "rb") as source:
            parquet = ParquetFile(source, pre_buffer=False)
            for batch in parquet.iter_batches(batch_size=512, use_threads=False):
                yield from batch.to_pylist()


def saved_articles(output_dir: Path) -> dict[str, int]:
    """Учитывает статьи в каталоге ввода и в архиве LightRAG."""
    sizes = {}
    for directory in (output_dir, output_dir / "__parsed__"):
        for path in directory.glob("wikipedia_en_*.txt"):
            if ARTICLE_FILENAME.fullmatch(path.name) and path.is_file():
                try:
                    sizes[path.name] = path.stat().st_size
                except FileNotFoundError:
                    # LightRAG мог переместить файл в архив во время обхода.
                    continue
    return sizes


def write_article(path: Path, content: bytes) -> None:
    # При сбое может остаться .part. Сканер LightRAG его пропускает.
    file = NamedTemporaryFile(dir=path.parent, suffix=".part", delete=False)
    temporary_path = Path(file.name)
    try:
        with file:
            file.write(content)
        temporary_path.replace(path)
    finally:
        temporary_path.unlink(missing_ok=True)


def download_corpus(output_dir: Path, target_bytes: int) -> tuple[int, int]:
    output_dir.mkdir(parents=True, exist_ok=True)
    existing = saved_articles(output_dir)
    total_bytes = sum(existing.values())
    if total_bytes >= target_bytes:
        return len(existing), total_bytes

    from tqdm import tqdm

    with (
        closing(wikipedia_articles()) as articles,
        tqdm(
            total=target_bytes,
            initial=total_bytes,
            unit="B",
            unit_scale=True,
            desc="Wikipedia",
        ) as progress,
    ):
        for article in articles:
            name = f"wikipedia_en_{article['id']}.txt"
            if not ARTICLE_FILENAME.fullmatch(name):
                raise ValueError(f"Неожиданный идентификатор статьи: {article['id']!r}")
            if name in existing:
                continue

            body = article["text"].strip()
            if not body:
                continue
            content = f"{article['title']}\n{article['url']}\n\n{body}\n".encode(
                "utf-8"
            )
            write_article(output_dir / name, content)
            existing[name] = len(content)
            progress.update(min(len(content), target_bytes - total_bytes))
            total_bytes += len(content)
            if total_bytes >= target_bytes:
                return len(existing), total_bytes

    raise SystemExit(
        f"Достигнут конец набора данных. Сохранено {len(existing):,} статей "
        f"({total_bytes / BYTES_PER_MB:.2f} МБ из {target_bytes / BYTES_PER_MB:g} МБ)."
    )


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--size-mb",
        type=int,
        default=2_000,
        help="целевой объём в МБ (по умолчанию 2000)",
    )
    parser.add_argument(
        "--output-dir",
        type=Path,
        default=DEFAULT_OUTPUT_DIR,
        help="каталог для статей (по умолчанию data/inputs)",
    )
    args = parser.parse_args()
    if args.size_mb <= 0:
        parser.error("--size-mb должен быть положительным")

    try:
        count, total_bytes = download_corpus(
            args.output_dir, args.size_mb * BYTES_PER_MB
        )
    except ModuleNotFoundError as exc:
        if exc.name not in {"huggingface_hub", "pyarrow", "tqdm"}:
            raise
        raise SystemExit(
            "Установите зависимости: python -m pip install huggingface_hub pyarrow tqdm"
        ) from None
    print(
        f"[OK] {count:,} статей, {total_bytes / BYTES_PER_MB:.2f} МБ — {args.output_dir}"
    )


if __name__ == "__main__":
    main()
