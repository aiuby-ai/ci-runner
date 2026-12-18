# Base da imagem dotnet8 do executor de CI (0.20.0, Lote 2 de dez/2026): SDK do .NET 8 (imagem oficial da Microsoft
# em Alpine 3.24, fixada por digest no build.sh). A camada do executor (../Dockerfile) vem por cima, com BASE=esta.
#
# O CLI grava a primeira execução e os pacotes no /work: DOTNET_CLI_HOME=/work/home e NUGET_PACKAGES (preset nuget).
# MSBUILDDISABLENODEREUSE: nenhum nó do MSBuild fica vivo entre steps (o executor mataria de qualquer jeito).
# 0.20.1 (prova real de 10/12/2026):
#  - DOTNET_EnableWriteXorExecute=0: com W^X o runtime mapeia um arquivo grande e morre com SIGXFSZ sob o `ulimit -f`
#    do step (exit 153, "File size limit exceeded" já no `dotnet --version`).
#  - NUGET_CERT_REVOCATION_MODE=offline: a checagem de revogação (CRL/OCSP na porta 80) é barrada pela regra de saída
#    e prendia o restore por ~10 min. A assinatura dos pacotes continua conferida; só a consulta de revogação online sai.
ARG DOTNET_BASE
FROM ${DOTNET_BASE}
RUN set -eux; dotnet --list-sdks | grep -q '^8\.'; mkdir -p /opt/executor; \
    printf '%s\n' 'DOTNET_CLI_HOME=/work/home' 'NUGET_PACKAGES=/work/.cache/nuget/packages' 'DOTNET_CLI_TELEMETRY_OPTOUT=1' 'DOTNET_NOLOGO=1' \
      'DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1' 'DOTNET_GENERATE_ASPNET_CERTIFICATE=false' 'DOTNET_RUNNING_IN_CONTAINER=true' \
      'MSBUILDDISABLENODEREUSE=1' 'DOTNET_USE_POLLING_FILE_WATCHER=true' \
      'DOTNET_EnableWriteXorExecute=0' 'NUGET_CERT_REVOCATION_MODE=offline' >/opt/executor/image-env; \
    echo 1024 >/opt/executor/step-nproc; \
    chmod 0444 /opt/executor/image-env /opt/executor/step-nproc; \
    rm -rf /root/.dotnet /root/.nuget /tmp/*
