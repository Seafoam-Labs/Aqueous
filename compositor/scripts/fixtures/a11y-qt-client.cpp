// SPDX-License-Identifier: GPL-3.0-only
// Small real Qt6 Widgets client for the optional accessibility acceptance path.
#include <QApplication>
#include <QLabel>
#include <QLineEdit>
#include <QPushButton>
#include <QTimer>
#include <QVBoxLayout>
#include <QWidget>
#include <cstdio>

int main(int argc, char **argv) {
    QApplication app(argc, argv);
    app.setApplicationName("Aqueous Qt A11y Probe");
    app.setDesktopFileName("org.aqueous.QtA11yProbe");

    QWidget window;
    window.setWindowTitle("Aqueous Qt A11y Probe");
    window.resize(360, 220);
    auto *layout = new QVBoxLayout(&window);
    layout->addWidget(new QLabel("Aqueous Qt accessibility probe"));
    layout->addWidget(new QPushButton("Qt probe action"));
    auto *entry = new QLineEdit();
    entry->setAccessibleName("Qt probe entry");
    layout->addWidget(entry);
    window.show();

    QTimer::singleShot(300, [] {
        std::puts("READY");
        std::fflush(stdout);
    });
    return app.exec();
}
