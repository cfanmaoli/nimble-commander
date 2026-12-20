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
}

TEST_CASE(PREFIX "Leaves unknown and binary extensions to content analysis")
{
    CHECK(ClassifyViewerFileType("/tmp/archive.bin") == FileTypeGroup::Other);
    CHECK(DefaultModeForFileType("/tmp/archive.bin") == std::nullopt);
    CHECK(DefaultModeForFileType("/tmp/a.out") == std::nullopt);
    CHECK(DefaultModeForFileType("/tmp/my_binary_without_ext") == std::nullopt);
}

#undef PREFIX
