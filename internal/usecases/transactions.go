package usecases

import (
	"context"
	"database/sql"
	"errors"

	"github.com/markHiarley/payments/internal/models"
	"github.com/markHiarley/payments/internal/platform/apperr"
	"github.com/markHiarley/payments/internal/repository"
)

// ErrTransactionConcluded reports an idempotent replay: the transfer already
// exists, so the caller gets the same success answer without moving money.
var ErrTransactionConcluded = errors.New("transaction already completed")

type TransactionUseCase struct {
	repo    repository.TransactionRepository
	accRepo repository.AccountRepository
}

func NewTransactionUsecase(repo repository.TransactionRepository, accRepo repository.AccountRepository) *TransactionUseCase {
	return &TransactionUseCase{
		repo:    repo,
		accRepo: accRepo,
	}
}

func (r *TransactionUseCase) Transfer(ctx context.Context, t *models.Transaction, email string) error {
	acc, err := r.accRepo.FindByEmail(ctx, email)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return apperr.NotFound(apperr.CodeAccountNotFound, "conta de origem não encontrada")
		}
		return err
	}
	t.FromAccountID = acc.ID

	if err := r.repo.Transfer(ctx, t); err != nil {
		if errors.Is(err, repository.ErrTransactionAlreadyApplied) {
			return ErrTransactionConcluded
		}
		return err
	}

	return nil
}
