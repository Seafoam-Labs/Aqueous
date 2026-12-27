// SPDX-License-Identifier: GPL-3.0-only
// Small real GTK4 client used by the private AT-SPI integration test.
// It exposes a normal toplevel, a labelled button/entry, a modal dialog and a
// popover, and accepts simple commands on stdin to change title or close
// transient UI without restarting the application.
#include <gtk/gtk.h>
#include <stdio.h>
#include <string.h>

static GtkWindow *main_window;
static GtkWindow *dialog;
static GtkPopover *popover;
static GtkWidget *anchor;
static GtkApplication *application;
static GIOChannel *stdin_channel;

static void focus_enter(GtkEventControllerFocus *controller, gpointer data) {
    (void)controller;
    printf("FOCUS %s\n", (const char *)data);
    fflush(stdout);
}

static void attach_focus_logging(GtkWidget *widget, const char *label) {
    GtkEventController *controller = gtk_event_controller_focus_new();
    g_signal_connect(controller, "enter", G_CALLBACK(focus_enter), (gpointer)label);
    gtk_widget_add_controller(widget, controller);
}

static void entry_changed(GtkEditable *editable, gpointer data) {
    (void)data;
    printf("ENTRY %s\n", gtk_editable_get_text(editable));
    fflush(stdout);
}

static gboolean ready(gpointer data) {
    (void)data;
    puts("READY");
    fflush(stdout);
    return G_SOURCE_REMOVE;
}

static void close_dialog(void) {
    if (dialog) {
        gtk_window_destroy(dialog);
        dialog = NULL;
    }
}

static void close_popup(void) {
    if (popover) {
        if (gtk_widget_get_mapped(GTK_WIDGET(popover))) gtk_popover_popdown(popover);
        gtk_widget_unparent(GTK_WIDGET(popover));
        popover = NULL;
    }
}

static gboolean report_popup(gpointer data) {
    (void)data;
    if (!popover || !gtk_widget_get_mapped(GTK_WIDGET(popover))) return G_SOURCE_CONTINUE;
    graphene_rect_t bounds;
    if (!gtk_widget_compute_bounds(GTK_WIDGET(popover), GTK_WIDGET(main_window), &bounds)) {
        bounds = GRAPHENE_RECT_INIT(0, 0, 0, 0);
    }
    printf("POPUP_READY %.2f %.2f %.2f %.2f\n",
           bounds.origin.x, bounds.origin.y, bounds.size.width, bounds.size.height);
    fflush(stdout);
    return G_SOURCE_REMOVE;
}

static void open_dialog(void) {
    if (dialog) return;
    dialog = GTK_WINDOW(gtk_window_new());
    gtk_window_set_title(dialog, "Aqueous A11y Dialog");
    gtk_window_set_transient_for(dialog, main_window);
    gtk_window_set_modal(dialog, TRUE);
    gtk_window_set_default_size(dialog, 320, 180);
    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 12);
    gtk_widget_set_margin_top(box, 16);
    gtk_widget_set_margin_bottom(box, 16);
    gtk_widget_set_margin_start(box, 16);
    gtk_widget_set_margin_end(box, 16);
    gtk_box_append(GTK_BOX(box), gtk_label_new("Aqueous accessibility dialog"));
    gtk_box_append(GTK_BOX(box), gtk_button_new_with_label("Dialog action"));
    gtk_window_set_child(dialog, box);
    gtk_window_present(dialog);
    puts("DIALOG_READY");
    fflush(stdout);
}

static void open_popup(void) {
    if (popover) return;
    popover = GTK_POPOVER(gtk_popover_new());
    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
    gtk_widget_set_margin_top(box, 10);
    gtk_widget_set_margin_bottom(box, 10);
    gtk_widget_set_margin_start(box, 10);
    gtk_widget_set_margin_end(box, 10);
    gtk_box_append(GTK_BOX(box), gtk_label_new("Aqueous accessibility popup"));
    gtk_box_append(GTK_BOX(box), gtk_button_new_with_label("Popup action"));
    gtk_popover_set_child(popover, box);
    gtk_widget_set_parent(GTK_WIDGET(popover), anchor);
    gtk_popover_popup(popover);
    g_timeout_add(50, report_popup, NULL);
}

static gboolean on_stdin(GIOChannel *source, GIOCondition condition, gpointer data) {
    (void)data;
    if (condition & (G_IO_HUP | G_IO_ERR)) {
        g_io_channel_unref(source);
        stdin_channel = NULL;
        return G_SOURCE_REMOVE;
    }
    char *line = NULL;
    gsize length = 0;
    GError *error = NULL;
    GIOStatus status = g_io_channel_read_line(source, &line, &length, NULL, &error);
    if (status != G_IO_STATUS_NORMAL) {
        if (error) g_error_free(error);
        return G_SOURCE_CONTINUE;
    }
    while (length > 0 && (line[length - 1] == '\n' || line[length - 1] == '\r')) line[--length] = '\0';
    if (strcmp(line, "dialog") == 0) open_dialog();
    else if (strcmp(line, "dialog-close") == 0) close_dialog();
    else if (strcmp(line, "popup") == 0) open_popup();
    else if (strcmp(line, "popup-close") == 0) close_popup();
    else if (strncmp(line, "title ", 6) == 0) {
        if (main_window) gtk_window_set_title(main_window, line + 6);
        puts("OK");
        fflush(stdout);
    } else if (strcmp(line, "quit") == 0) {
        g_application_quit(G_APPLICATION(application));
    }
    g_free(line);
    return G_SOURCE_CONTINUE;
}

static void activate(GtkApplication *app, gpointer data) {
    (void)data;
    application = app;
    main_window = GTK_WINDOW(gtk_application_window_new(app));
    gtk_window_set_title(main_window, "Aqueous A11y Probe");
    gtk_window_set_default_size(main_window, 480, 320);

    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 12);
    gtk_widget_set_margin_top(box, 16);
    gtk_widget_set_margin_bottom(box, 16);
    gtk_widget_set_margin_start(box, 16);
    gtk_widget_set_margin_end(box, 16);
    GtkWidget *heading = gtk_label_new("Aqueous accessibility probe");
    gtk_box_append(GTK_BOX(box), heading);
    anchor = gtk_button_new_with_label("Probe action");
    attach_focus_logging(anchor, "button");
    gtk_box_append(GTK_BOX(box), anchor);
    GtkWidget *entry = gtk_entry_new();
    gtk_accessible_update_property(GTK_ACCESSIBLE(entry),
        GTK_ACCESSIBLE_PROPERTY_LABEL, "Probe entry", -1);
    attach_focus_logging(entry, "entry");
    g_signal_connect(entry, "changed", G_CALLBACK(entry_changed), NULL);
    gtk_box_append(GTK_BOX(box), entry);
    gtk_window_set_child(main_window, box);
    gtk_window_present(main_window);
    g_timeout_add(300, ready, NULL);
}

int main(int argc, char **argv) {
    const char *app_id = argc > 1 ? argv[1] : "org.aqueous.A11yProbe";
    /* Keep the Wayland app_id stable even without a session bus. */
    g_set_prgname(app_id);
    GtkApplication *app = gtk_application_new(app_id, G_APPLICATION_NON_UNIQUE);
    g_signal_connect(app, "activate", G_CALLBACK(activate), NULL);
    stdin_channel = g_io_channel_unix_new(0);
    g_io_add_watch(stdin_channel, G_IO_IN | G_IO_HUP | G_IO_ERR, on_stdin, NULL);
    /* Consume the optional app-id argument here; GtkApplication would treat it
     * as a file to open if it were passed through to g_application_run. */
    char *app_argv[] = { argv[0], NULL };
    int status = g_application_run(G_APPLICATION(app), 1, app_argv);
    if (stdin_channel) g_io_channel_unref(stdin_channel);
    g_object_unref(app);
    return status;
}
