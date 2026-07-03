# Guía de migración: Docker Compose → AWS ECS Fargate
## Proyecto Innovatech Chile (front_despacho + back-Ventas + back-Despachos)

---

## 0. Bugs corregidos antes de migrar

Estos errores estaban en el proyecto original y habrían roto el deploy en AWS:

| Archivo | Problema | Corrección |
|---|---|---|
| `TableDespachos.jsx`, `FormDespacho.jsx`, `FormCierreDespacho.jsx`, `TableCompras.jsx` | Llamaban a IPs privadas rotas (`192.168.3.20`, `192.168.30`, `192.168.320`) | Se cambiaron a rutas relativas (`/api/v1/despachos`, `/api/v1/ventas`) que viajan al mismo origen (el ALB) |
| `nginx.conf` | Escuchaba en `8080` pero el `Dockerfile` decía `EXPOSE 80`; además hacía `proxy_pass` a una IP fija de EC2 (`172.31.44.90`) que no existe en Fargate | Se eliminó el proxy interno; nginx ahora solo sirve el SPA (React) y el `EXPOSE` se alineó a `8080` |
| `deploy.yml` | No compilaba/subía la imagen de `back-ventas`; el job de deploy no correspondía a 3 servicios reales | Se agregó el build/push faltante y se separaron los 3 `update-service` |

**Decisión de arquitectura clave:** en vez de que nginx haga de proxy interno hacia los backends (frágil, depende de IPs), el **Application Load Balancer enruta por path directamente a cada servicio**:
- `/api/v1/despachos/*` → target group del backend Despachos (puerto 8081)
- `/api/v1/ventas/*` → target group del backend Ventas (puerto 8080)
- cualquier otra ruta → target group del frontend (puerto 8080)

Esto es más simple, no depende de IPs internas que cambian en cada redeploy de Fargate, y es el patrón estándar de ALB con ECS.

---

## 1. Arquitectura final

```
                         Internet
                            │
                    ┌───────▼────────┐
                    │  ALB (puerto 80)│
                    └───────┬────────┘
          ┌──────────────────┼──────────────────┐
          │ default          │ /api/v1/despachos*│ /api/v1/ventas*
    ┌─────▼─────┐     ┌──────▼───────┐    ┌──────▼──────┐
    │  Frontend  │     │Back-Despachos│    │ Back-Ventas │
    │ ECS Fargate│     │ ECS Fargate  │    │ ECS Fargate │
    │  :8080     │     │   :8081      │    │   :8080     │
    └────────────┘     └──────┬───────┘    └──────┬──────┘
                               │                    │
                               └────────┬───────────┘
                                    ┌────▼────┐
                                    │   RDS   │
                                    │  MySQL  │
                                    └─────────┘
```

- **ECS Cluster**: `innovatech-cluster`, tipo Fargate (sin servidores que administrar)
- **3 servicios ECS**, uno por contenedor, cada uno con su propia Task Definition
- **1 ALB** con 3 Target Groups y reglas de enrutamiento por path
- **ECR**: 3 repositorios (`innovatech-frontend`, `innovatech-back-despachos`, `innovatech-back-ventas`)
- **IAM**: un `ecsTaskExecutionRole` compartido (permiso para hacer pull de ECR y escribir logs en CloudWatch)
- **Security Groups**: el ALB acepta tráfico público en el puerto 80; cada servicio solo acepta tráfico proveniente del SG del ALB; RDS solo acepta tráfico desde los SG de los backends
- **Autoscaling**: Target Tracking por CPU (60%), min 1 / max 3 tareas, por cada servicio
- **CI/CD**: GitHub Actions en la rama `deploy` → build & push a ECR → `force-new-deployment` en los 3 servicios ECS

## 2. Justificación técnica (para IE8 — fundamentos de orquestación)

- **Escalabilidad**: autoscaling por CPU en cada servicio de forma independiente (el backend de ventas puede escalar sin que el de despachos lo haga)
- **Alta disponibilidad**: tareas distribuidas en 2 subredes/AZs distintas, detrás del ALB
- **Tolerancia a fallos**: si una tarea falla el healthcheck del ALB, ECS la reemplaza automáticamente (`desired count` se mantiene)
- **Automatización operativa**: Fargate elimina la gestión de instancias EC2; el pipeline hace redeploy automático en cada push a `deploy`

## 3. Pasos de ejecución

1. Completa las variables de la **Fase 0** en `00-migracion-completa.sh` (VPC, subredes públicas, endpoint/usuario/password de tu RDS existente)
2. Edita `task-def-back-despachos.json` y `task-def-back-ventas.json`: reemplaza `REEMPLAZAR_CON_ENDPOINT_RDS`, `REEMPLAZAR_USUARIO`, `REEMPLAZAR_PASSWORD`
3. Verifica en tu RDS que existan las bases `despachos_db` y `ventas_db` (o ajusta los nombres en los task-def)
4. Ejecuta el script por fases (Fase 1 a 9), revisando el output de cada una
5. Configura los secrets de GitHub (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`) en Settings → Secrets → Actions del repo `Unluccky/Caso-semestral-devops`
6. Haz push a la rama `deploy` y verifica que el pipeline corra en GitHub Actions
7. Abre el DNS del ALB (te lo imprime la Fase 6) en el navegador — ahí debe cargar el frontend, y los CRUD deben funcionar contra ambos backends

## 4. Validación funcional (para la demo en vivo, IE9/IE10)

- Frontend accesible públicamente vía DNS del ALB
- `curl http://<DNS-ALB>/api/v1/despachos` y `curl http://<DNS-ALB>/api/v1/ventas` deben responder JSON
- Logs en CloudWatch: grupos `/ecs/innovatech-frontend`, `/ecs/innovatech-back-despachos`, `/ecs/innovatech-back-ventas`
- Simular carga (ej. `hey` o `ab`) contra un endpoint para mostrar el autoscaling subiendo el `desired count`
- Forzar un redeploy (`git push` a `deploy`) y mostrar que el servicio se mantiene disponible durante el rolling update

## 5. Notas / cosas que quedan pendientes de decidir contigo

- Asumí que reusas la **VPC y el RDS MySQL** que ya tenías de EP2/EP3 (según lo que mencionaste antes). Si es una VPC/RDS nueva, dime y te agrego los comandos de creación de VPC, subredes e instancia RDS.
- Los `task-def-*.json` usan variables de entorno en texto plano para las credenciales de BD, igual que tu `docker-compose.yml` original. Si quieres subirlo de nivel para la rúbrica, puedo migrarlas a **AWS Secrets Manager** (se ve mejor en la defensa técnica).
- Health check de los backends usa `/v3/api-docs` (viene gratis por `springdoc-openapi`, no requiere agregar Actuator). Si prefieres un endpoint de salud más "serio", puedo agregar `spring-boot-starter-actuator` y usar `/actuator/health`.
