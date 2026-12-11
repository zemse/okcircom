pragma circom 2.2.3;

// Calls of functions whose returns differ in length stored into rows chosen by indexes holding calls,
// which run before the store: in a template, in a function and at an index a call makes known. The input
// reads no cell a shorter return leaves, where circom's wasm and C++ witnesses differ. `f` is called first,
// so circom numbers it before `g` as okcircom does.
function f(x) {
    if (x == 0) {
        return [3, 4];
    }
    return [1, 2, 5];
}

function g(x) {
    return 1 - x;
}

function h(x) {
    var v[2][3];
    v[1][2] = 8;
    v[0][2] = 6;
    v[g(x)] = f(x);
    return v[0][2] + v[1][2] * 10 + v[g(x)][0] * 100;
}

template IndexCall() {
    signal input a;
    signal output b;
    var w[3] = f(a);
    var v[2][3];
    v[0][2] = 7;
    v[1][2] = 9;
    v[g(a)] = f(1 - a);
    var u[2][2][3];
    u[g(a)][g(1 - a)] = f(a);
    v[g(1)] = f(a + 1);
    var s = w[0] + w[2] * 10;
    s = s * 100 + v[0][0] + v[0][1] * 10 + v[1][2] * 100;
    s = s * 1000 + u[0][1][0] + u[0][1][1] * 10 + u[0][1][2] * 100;
    b <-- s * 1000 + h(a);
}

component main = IndexCall();
