ALTER TABLE instance
  ADD COLUMN version TEXT CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci NULL AFTER is_active;
