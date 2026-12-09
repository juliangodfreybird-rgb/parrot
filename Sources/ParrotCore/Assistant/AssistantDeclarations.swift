extension AssistantTools {
    static var declarations: [[String: Any]] {
        func string(_ description: String) -> [String: Any] { ["type": "STRING", "description": description] }
        func whole(_ description: String) -> [String: Any] { ["type": "INTEGER", "description": description] }
        func array(_ items: [String: Any]) -> [String: Any] { ["type": "ARRAY", "items": items] }
        func object(_ properties: [String: Any], required: [String]) -> [String: Any] {
            ["type": "OBJECT", "properties": properties, "required": required]
        }
        func tool(_ name: String, _ description: String, _ properties: [String: Any] = [:],
                  required: [String] = []) -> [String: Any] {
            var declaration: [String: Any] = ["name": name, "description": description]
            if !properties.isEmpty { declaration["parameters"] = object(properties, required: required) }
            return declaration
        }

        let place = string("Place ID returned by a tool in this request.")
        let saved = string("ID returned by list_saved or create_save.")
        let query = ["query": string("Place, address or venue to find."), "near_id": place]
        let setup = [
            "kind": string("teleport, route, wander or house. Required unless using saved_id."),
            "saved_id": saved,
            "place_id": string("Destination ID for Teleport, center ID for Town Wander."),
            "mode": string("walk, bike or drive for Route. walk or bike for Wander."),
            "stop_ids": array(place),
            "speed_percent": whole("Route speed as a percent of normal speed."),
            "style": string("town or park for Wander. Park requires existing verified paths."),
            "radius_meters": whole("Town Wander radius in meters, 50–10000."),
            "start_id": place,
            "path_ids": array(array(place)),
            "corner_ids": array(place),
            "bedroom_id": place,
            "activity": whole("House daytime activity, 1–5.")
        ]
        var step = setup
        step["minutes"] = [
            "type": "INTEGER", "minimum": AssistantStep.minuteRange.lowerBound,
            "maximum": AssistantStep.minuteRange.upperBound,
            "description": "Minutes to stay or wander, or estimated travel minutes for a route that ends on arrival."
        ]
        return [
            tool("search_places", "Search real nearby venues. Defaults to the map center.", query, required: ["query"]),
            tool("geocode", "Resolve a named place or address into verified places.", query, required: ["query"]),
            tool("find_house_outline", "Find real building corners in downloaded Town maps at a verified address.", [
                "place_id": place
            ], required: ["place_id"]),
            tool("set_up", "Prepare one tab. Route uses stop_ids, House uses verified corner_ids or saved_id.", setup),
            tool("list_settings", "Read safe settings and their allowed values."),
            tool("change_setting", "Change one setting with Undo.", [
                "setting": string("Setting from list_settings."), "value": string("Allowed value from list_settings.")
            ], required: ["setting", "value"]),
            tool("list_saved", "List favorites, saved routes, wanders, houses, or Home.", [
                "kind": string("all, favorite, route, wander, house or home."),
                "offset": whole("Start at zero or use next_offset from the previous page.")
            ], required: ["kind"]),
            tool("get_saved", "Return verified place IDs from a listed saved item.", ["id": saved], required: ["id"]),
            tool("load_saved", "Load a saved item into its tab, ready for the user.", ["id": saved], required: ["id"]),
            tool("create_save", "Save a new favorite (Teleport) or library item. Defaults to the last setup from this request.", [
                "name": string("Display name for the new item."), "setup": object(setup, required: [])
            ], required: ["name"]),
            tool("delete_save", "Delete a save created in this request.", ["id": saved], required: ["id"]),
            tool("propose_plan", "Show 2–8 steps for the user to review and start as one plan. Total duration must be at most 960 minutes. Routes include every stop, starting from the phone’s current position.", [
                "steps": array(object(step, required: ["minutes"]))
            ], required: ["steps"])
        ]
    }
}
