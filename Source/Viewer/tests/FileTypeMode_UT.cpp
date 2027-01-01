// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <Viewer/FileTypeMode.h>

#define PREFIX "FileTypeMode "

using nc::viewer::ClassifyViewerFileType;
using nc::viewer::DefaultModeForFileType;
using nc::viewer::FileTypeGroup;
using nc::viewer::ViewMode;

TEST_CASE(PREFIX "Routes source code and text files to Text mode")
{
    CHECK(DefaultModeForFileType("/tmp/run_clang_format.sh", true) == ViewMode::Text);
    CHECK(DefaultModeForFileType("/tmp/main.cpp", true) == ViewMode::Text);
    CHECK(DefaultModeForFileType("/tmp/app.swift", true) == ViewMode::Text);
    CHECK(DefaultModeForFileType("/tmp/index.ts", true) == ViewMode::Text);
    CHECK(DefaultModeForFileType("/tmp/index.ts", false) == ViewMode::Text);
    CHECK(DefaultModeForFileType("/tmp/Component.tsx", true) == ViewMode::Text);
    CHECK(DefaultModeForFileType("/tmp/Makefile", true) == ViewMode::Text);
    CHECK(DefaultModeForFileType("/tmp/Dockerfile", false) == ViewMode::Text);
    CHECK(DefaultModeForFileType("/tmp/.zshrc", false) == ViewMode::Text);
    CHECK(DefaultModeForFileType("/tmp/notes.md", true) == ViewMode::Text);
    CHECK(DefaultModeForFileType("/tmp/config.json", true) == ViewMode::Text);
}

TEST_CASE(PREFIX "Routes CSV, TSV, and TAB files to Table mode")
{
    CHECK(ClassifyViewerFileType("/tmp/data.csv") == FileTypeGroup::Table);
    CHECK(DefaultModeForFileType("/tmp/data.csv") == ViewMode::Table);
    CHECK(DefaultModeForFileType("/tmp/data.CSV", true) == ViewMode::Table);
    CHECK(DefaultModeForFileType("/tmp/export.tsv") == ViewMode::Table);
    CHECK(DefaultModeForFileType("/tmp/records.tab") == ViewMode::Table);
}

TEST_CASE(PREFIX "Routes images, PDFs, Office documents, and media to Preview (QuickLook) mode")
{
    CHECK(ClassifyViewerFileType("/tmp/report.pdf") == FileTypeGroup::PDFAndImage);
    CHECK(DefaultModeForFileType("/tmp/report.pdf") == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/photo.png") == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/photo.JPG") == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/photo.heic") == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/diagram.svg", true) == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/doc.docx") == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/sheet.xlsx") == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/slides.pptx") == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/rich.rtf") == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/movie.mp4") == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/clip.mov") == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/song.mp3") == ViewMode::Preview);
}

TEST_CASE(PREFIX "Routes archive formats to Archive mode while keeping Office ZIPs in Preview")
{
    CHECK(ClassifyViewerFileType("/tmp/bundle.zip") == FileTypeGroup::Archive);
    CHECK(DefaultModeForFileType("/tmp/bundle.zip") == ViewMode::Archive);
    CHECK(DefaultModeForFileType("/tmp/backup.tar") == ViewMode::Archive);
    CHECK(DefaultModeForFileType("/tmp/src.tar.gz") == ViewMode::Archive);
    CHECK(DefaultModeForFileType("/tmp/src.tgz") == ViewMode::Archive);
    CHECK(DefaultModeForFileType("/tmp/pack.7z") == ViewMode::Archive);
    CHECK(DefaultModeForFileType("/tmp/pack.rar") == ViewMode::Archive);
    CHECK(DefaultModeForFileType("/tmp/data.xz") == ViewMode::Archive);
    CHECK(DefaultModeForFileType("/tmp/data.bz2") == ViewMode::Archive);
    CHECK(DefaultModeForFileType("/tmp/data.zst") == ViewMode::Archive);
    CHECK(DefaultModeForFileType("/tmp/disk.iso") == ViewMode::Archive);
    CHECK(DefaultModeForFileType("/tmp/app.jar") == ViewMode::Archive);
    CHECK(DefaultModeForFileType("/tmp/setup.cab") == ViewMode::Archive);

    // ZIP-based Office/book containers must stay in QuickLook Preview mode.
    CHECK(DefaultModeForFileType("/tmp/report.docx") == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/sheet.xlsx") == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/slides.pptx") == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/book.epub") == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/doc.pages") == ViewMode::Preview);

    // Unmetered legacy compression/package extensions must not route to Archive inspection mode.
    CHECK(ClassifyViewerFileType("/tmp/old.lz") != FileTypeGroup::Archive);
    CHECK(ClassifyViewerFileType("/tmp/old.tlz") != FileTypeGroup::Archive);
    CHECK(ClassifyViewerFileType("/tmp/old.lzo") != FileTypeGroup::Archive);
    CHECK(ClassifyViewerFileType("/tmp/pkg.rpm") != FileTypeGroup::Archive);
    CHECK(ClassifyViewerFileType("/tmp/old.z") != FileTypeGroup::Archive);
}

TEST_CASE(PREFIX "Leaves unknown and binary extensions to content analysis")
{
    CHECK(ClassifyViewerFileType("/tmp/archive.bin") == FileTypeGroup::Other);
    CHECK(DefaultModeForFileType("/tmp/archive.bin") == std::nullopt);
    CHECK(DefaultModeForFileType("/tmp/a.out") == std::nullopt);
    CHECK(DefaultModeForFileType("/tmp/my_binary_without_ext") == std::nullopt);
}

TEST_CASE(PREFIX "Applies archive_default_mode option without overriding Office containers")
{
    using nc::viewer::FileTypeModeOptions;

    const FileTypeModeOptions hex_opts{.archive_default_mode = ViewMode::Hex};
    CHECK(DefaultModeForFileType("/tmp/bundle.zip", false, hex_opts) == ViewMode::Hex);
    CHECK(DefaultModeForFileType("/tmp/src.tar.gz", false, hex_opts) == ViewMode::Hex);
    CHECK(DefaultModeForFileType("/tmp/pack.7z", false, hex_opts) == ViewMode::Hex);
    CHECK(DefaultModeForFileType("/tmp/report.docx", false, hex_opts) == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/sheet.xlsx", false, hex_opts) == ViewMode::Preview);

    const FileTypeModeOptions ql_opts{.archive_default_mode = ViewMode::Preview};
    CHECK(DefaultModeForFileType("/tmp/bundle.zip", false, ql_opts) == ViewMode::Preview);

    const FileTypeModeOptions invalid_opts{.archive_default_mode = ViewMode::Text};
    CHECK(DefaultModeForFileType("/tmp/bundle.zip", false, invalid_opts) == ViewMode::Archive);
}

TEST_CASE(PREFIX "Applies quicklook_preferred_extensions overrides and wildcard")
{
    using nc::viewer::FileTypeModeOptions;

    const FileTypeModeOptions opts{.quicklook_preferred_extensions = "md, .HTML ; yml, zip, csv"};
    CHECK(DefaultModeForFileType("/tmp/notes.md", true, opts) == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/index.html", true, opts) == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/config.YML", true, opts) == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/bundle.zip", false, opts) == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/data.csv", false, opts) == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/data.tsv", false, opts) == ViewMode::Table);
    CHECK(DefaultModeForFileType("/tmp/main.cpp", true, opts) == ViewMode::Text);
    CHECK(DefaultModeForFileType("/tmp/config.json", true, opts) == ViewMode::Text);
    CHECK(DefaultModeForFileType("/tmp/archive.bin", false, opts) == std::nullopt);

    const FileTypeModeOptions wildcard{.quicklook_preferred_extensions = " * "};
    CHECK(DefaultModeForFileType("/tmp/main.cpp", true, wildcard) == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/notes.md", true, wildcard) == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/bundle.zip", false, wildcard) == ViewMode::Preview);
    CHECK(DefaultModeForFileType("/tmp/my_binary_without_ext", false, wildcard) == ViewMode::Preview);
}

#undef PREFIX
