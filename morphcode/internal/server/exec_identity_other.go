//go:build !unix

package server

func statFileIdentity(string) (ExecutableIdentity, bool, error) {
	return ExecutableIdentity{}, false, nil
}
