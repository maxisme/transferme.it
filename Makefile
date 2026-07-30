.PHONY: up down run vet generate smoke tidy client client-test client-app client-notarize

up:
	docker compose up -d

down:
	docker compose down

run:
	cd server && export $$(cat .env.example | xargs) && go run ./cmd/api

vet:
	cd server && go vet ./...

generate:
	cd server && go run github.com/sqlc-dev/sqlc/cmd/sqlc@v1.31.1 generate

smoke:
	cd server && bash scripts/smoke.sh

tidy:
	cd server && go mod tidy

client:
	cd client && swift build

client-test:
	cd client && swift test

client-app:
	cd client && bash scripts/bundle.sh

client-notarize:
	cd client && bash scripts/notarize.sh
