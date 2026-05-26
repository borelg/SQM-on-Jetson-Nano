from fastapi import Request


class AppState:
    def __init__(self, config_mgr, sqm_mgr, prereqs):
        self.config_mgr = config_mgr
        self.sqm_mgr = sqm_mgr
        self.prereqs = prereqs


def get_state(request: Request) -> AppState:
    return request.app.state.sqm
