FROM orthancteam/orthanc-pre-release:2026.12.17
# because we need this: https://orthanc.uclouvain.be/hg/orthanc-dicomweb/rev/7e8520d3b5cd

COPY robust-dicomweb-forwarder.lua /scripts/

ENV ORTHANC__LUA_SCRIPTS='["/scripts/robust-dicomweb-forwarder.lua"]'
ENV DICOM_WEB_PLUGIN_ENABLED="true"