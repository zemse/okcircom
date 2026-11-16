pragma circom 2.2.3;
function f() {
    var x = 1;
    {
        var c = (1 / x) + 2;
        {
            var x = 0;
            return c * 3;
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
