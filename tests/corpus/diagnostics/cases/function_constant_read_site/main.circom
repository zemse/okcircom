pragma circom 2.2.3;
function f() {
    var x = 1;
    {
        var c = 1 / x;
        {
            var x = 0;
            return c;
        }
    }
    x = 2;
    return 0;
}
template T() {
    signal input a;
    var q = f();
}
component main = T();
