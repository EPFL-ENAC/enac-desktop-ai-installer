mod jan;
mod portal;
mod prereq;
mod smoke;
mod types;
mod util;

#[tauri::command]
async fn quit_app(app: tauri::AppHandle) {
    app.exit(0);
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .manage(portal::PortalState::default())
        .plugin(tauri_plugin_opener::init())
        .invoke_handler(tauri::generate_handler![
            prereq::linux_prereq_status,
            jan::jan_status,
            jan::install_jan,
            jan::jan_running,
            jan::configure_jan,
            jan::launch_jan,
            smoke::smoke_test,
            portal::portal_reachable,
            portal::portal_start_login,
            portal::portal_get_form,
            portal::portal_list_keys,
            portal::portal_use_key,
            portal::portal_create_key,
            portal::portal_close,
            quit_app,
        ])
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}
