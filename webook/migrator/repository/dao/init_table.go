package dao

import (
	"gorm.io/gorm"
)

// InitTable migrator 控制库 5 张表的 AutoMigrate。
// 风格与 chat/repository/dao/init_table.go 一致：dao 层声明表清单，ioc 调用。
//
// 注：本库 DDL 真相源是 webook/migrations/migrator/（`make -f mk/db.mk up FAMILY=migrator`）。
// 这里的 AutoMigrate 只用于集成测试与空库快速起步——它不能改列类型、不能删列、不生成
// COMMENT，联调与生产一律以迁移为准。
func InitTable(db *gorm.DB) error {
	return db.AutoMigrate(
		&Task{},
		&Checkpoint{},
		&ValidateLog{},
		&AuditLog{},
		&DeadLetter{},
	)
}
