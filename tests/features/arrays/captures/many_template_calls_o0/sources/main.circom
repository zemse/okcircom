pragma circom 2.0.0;

// Nine templates whose bodies call a function: state the arrays lane keeps per template must not grow
// inside a call's frame, which is freed when the call's result is known (B50).
function f0(x) { var r = x; for (var i = 0; i < 1; i++) { r = r * 2 + 0; } return r; }
function f1(x) { var r = x; for (var i = 0; i < 2; i++) { r = r * 2 + 1; } return r; }
function f2(x) { var r = x; for (var i = 0; i < 3; i++) { r = r * 2 + 2; } return r; }
function f3(x) { var r = x; for (var i = 0; i < 1; i++) { r = r * 2 + 3; } return r; }
function f4(x) { var r = x; for (var i = 0; i < 2; i++) { r = r * 2 + 4; } return r; }
function f5(x) { var r = x; for (var i = 0; i < 3; i++) { r = r * 2 + 5; } return r; }
function f6(x) { var r = x; for (var i = 0; i < 1; i++) { r = r * 2 + 6; } return r; }
function f7(x) { var r = x; for (var i = 0; i < 2; i++) { r = r * 2 + 7; } return r; }
function f8(x) { var r = x; for (var i = 0; i < 3; i++) { r = r * 2 + 8; } return r; }
template T0(n) { signal input a[n]; signal output c; var v = f0(n); var s = 0; for (var i = 0; i < n; i++) { s += a[i] * v; } c <== s; }
template T1(n) { signal input a[n]; signal output c; var t[n]; for (var i = 0; i < n; i++) { t[i] = f1(i); } c <== a[0] * t[n - 1]; }
template T2(n) { signal input a[n]; signal output c; var v = f2(n); var s = 0; for (var i = 0; i < n; i++) { s += a[i] * v; } c <== s; }
template T3(n) { signal input a[n]; signal output c; var t[n]; for (var i = 0; i < n; i++) { t[i] = f3(i); } c <== a[0] * t[n - 1]; }
template T4(n) { signal input a[n]; signal output c; var v = f4(n); var s = 0; for (var i = 0; i < n; i++) { s += a[i] * v; } c <== s; }
template T5(n) { signal input a[n]; signal output c; var t[n]; for (var i = 0; i < n; i++) { t[i] = f5(i); } c <== a[0] * t[n - 1]; }
template T6(n) { signal input a[n]; signal output c; var v = f6(n); var s = 0; for (var i = 0; i < n; i++) { s += a[i] * v; } c <== s; }
template T7(n) { signal input a[n]; signal output c; var t[n]; for (var i = 0; i < n; i++) { t[i] = f7(i); } c <== a[0] * t[n - 1]; }
template T8(n) { signal input a[n]; signal output c; var v = f8(n); var s = 0; for (var i = 0; i < n; i++) { s += a[i] * v; } c <== s; }

template Main() {
    signal input x[2];
    signal output z;
    component c0 = T0(2);
    c0.a <== x;
    component c1 = T1(2);
    c1.a <== x;
    component c2 = T2(2);
    c2.a <== x;
    component c3 = T3(2);
    c3.a <== x;
    component c4 = T4(2);
    c4.a <== x;
    component c5 = T5(2);
    c5.a <== x;
    component c6 = T6(2);
    c6.a <== x;
    component c7 = T7(2);
    c7.a <== x;
    component c8 = T8(2);
    c8.a <== x;
    z <== c0.c + c1.c + c2.c + c3.c + c4.c + c5.c + c6.c + c7.c + c8.c;
}

component main = Main();
