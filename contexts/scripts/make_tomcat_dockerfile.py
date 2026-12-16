#!/usr/bin/env python3

import re
import sys

from jinja2 import Template

from config import (
    CONTEXT_APPS,
    BANNER9_ROOT,
    CLEANADDRESS_ADMIN_MODULES,
    CLEANADDRESS_ZIP_PASSWORD,
    CLEANADDRESS_SERVICES,
    HUBADO_HOST_UID,
    TIMEZONE,
)

SUPPORTED_CLEANADDRESS_SERVICES = {"admincommon", "general_ss", "sss"}

dockerfile_path = sys.argv[1]
context = re.match(r"contexts/(.*)/Dockerfile", dockerfile_path).groups()[0]

app_name = CONTEXT_APPS[context][0]

hubado_host_uid = HUBADO_HOST_UID
timezone = TIMEZONE

enabled_services = {
    svc for svc in re.split(r"[\s,]+", CLEANADDRESS_SERVICES.strip()) if svc
}
invalid_services = enabled_services - SUPPORTED_CLEANADDRESS_SERVICES
if invalid_services:
    sys.stderr.write(
        f"[cleanaddress] ERROR: Unsupported service(s) in CLEANADDRESS_SERVICES: "
        f"{', '.join(sorted(invalid_services))}. "
        f"Supported: {', '.join(sorted(SUPPORTED_CLEANADDRESS_SERVICES))}\n"
    )
    sys.exit(1)

cleanaddress_enabled = context in enabled_services

with open("/usr/local/share/Dockerfile_tomcat.j2") as f:
    template = Template(f.read())

print(
    template.render(
        app_name=app_name,
        context=context,
        hubado_host_uid=hubado_host_uid,
        timezone=timezone,
        cleanaddress_enabled=cleanaddress_enabled,
        cleanaddress_zip_password=CLEANADDRESS_ZIP_PASSWORD,
        cleanaddress_admin_modules=CLEANADDRESS_ADMIN_MODULES,
    )
)
