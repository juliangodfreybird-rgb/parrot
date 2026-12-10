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
        let startPlace = string("Optional verified place ID for the Town Wander starting point.")
        let query = [
            "query": string("Place, address or venue to find."),
            "near": string("Optional city or region text, such as Paris, France. Omit to search globally and near the user.")
        ]
        var search = query
        search["queries"] = array(string("One query per destination. Use instead of query to batch up to eight lookups in the same region."))
        let setup: [String: Any] = [
            "kind": string("teleport, route, wander or house. Required unless using saved_id."),
            "saved_id": saved,
            "place_id": string("Destination ID for Teleport."),
            "center": string("Place ID for the center of Town Wander."),
            "to": string("Destination ID for a Route from the current location. Use instead of stop_ids."),
            "mode": string("walk, bike or drive for Route. walk or bike for Wander."),
            "stop_ids": array(place),
            "speed_percent": whole("Route speed as a percent of normal speed."),
            "style": string("town or park for Wander. Park requires existing verified paths."),
            "radius_meters": whole("Town Wander radius in meters, 50–10000."),
            "start_place": startPlace,
            "duration_minutes": whole("Optional Town or Park Wander duration, 1–720 minutes."),
            "path_ids": array(array(place)),
            "corner_ids": array(place),
            "bedroom_id": place,
            "activity": whole("House daytime activity, 1–5.")
        ]
        let step = [
            "kind": string("travel, stay, wander, house or teleport. Teleport requires an explicit request to teleport or jump."),
            "to": string("Destination place ID for travel or teleport."),
            "at": string("Place ID for stay, immediately after arriving there."),
            "center": string("Place ID for the Town Wander center."),
            "mode": string("Choose per leg. In town, use the requested mode or walk. Drive between towns (about 5 km or more) unless asked otherwise. Wander uses walk or bike."),
            "radius_meters": whole("Town Wander radius in meters, 50–10000."),
            "start_place": startPlace,
            "duration_minutes": whole("For Wander only, an alternative to minutes."),
            "minutes": whole("1–720 minutes, required for stay, wander and house. Omit for teleport. Optional estimate for travel, which ends on arrival."),
            "saved_id": string("Optional saved Wander or House ID."),
            "corner_ids": array(place),
            "bedroom_id": place,
            "activity": whole("House daytime activity, 1–5."),
            "style": string("town or park for Wander. Park requires existing verified paths."),
            "path_ids": array(array(place))
        ]
        return [
            tool("search_places", "Search real places by query or queries. Returns up to five candidates per query.", search),
            tool("geocode", "Resolve a named place or address into verified places.", query, required: ["query"]),
            tool("current_place", "Return the current location as a verified place ID."),
            tool("find_house_outline", "Find real building corners in downloaded Town maps at a verified address.", [
                "place_id": place
            ], required: ["place_id"]),
            tool("set_up", "Prepare one activity for Start. Route uses to from the current location, or explicit stop_ids. House needs verified corner_ids or saved_id.", setup),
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
            tool("propose_plan", "Prepare up to eight steps for review and Start. Use verified place IDs. Travel starts where the preceding step ended, or at the current location. Total duration up to 960 minutes.", [
                "steps": array(object(step, required: ["kind"]))
            ], required: ["steps"])
        ]
    }
}
